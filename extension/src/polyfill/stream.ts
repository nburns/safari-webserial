import { BridgeError, type CallBody, type CallResult, type CallType, type Negotiated } from "../protocol";
import { decodeBase64, encodeBase64 } from "../protocol/base64";
import { OutboundBytes, chunkLimit } from "../protocol/flow";

export interface Caller {
  call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>>;
}

export function newStreamId(): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

export interface ChunkStats {
  messages: number;
  bytes: number;
  largest: number;
}

function record(stats: ChunkStats, n: number): void {
  stats.messages++;
  stats.bytes += n;
  stats.largest = Math.max(stats.largest, n);
}

/**
 * Sends bytes to a native stream with one write in flight. Everything queued while a write is in flight is
 * coalesced into the next message, up to min(negotiated maxChunkBytes, credit): chunk size follows the
 * offered load rather than a constant.
 */
export class StreamWriter {
  readonly stats: ChunkStats = { messages: 0, bytes: 0, largest: 0 };
  private readonly out = new OutboundBytes();
  private readonly waiters: { end: number; resolve: () => void; reject: (err: Error) => void }[] = [];
  private pumping = false;
  private failure: Error | null = null;

  constructor(
    private readonly bridge: Caller,
    readonly stream: string,
    private readonly negotiated: Negotiated,
    private credit: number,
    private readonly waitMs: number,
  ) {}

  /** Resolves once the app has accepted every byte of `bytes`. */
  write(bytes: Uint8Array): Promise<void> {
    if (this.failure !== null) return Promise.reject(this.failure);
    this.out.push(bytes.slice());
    const end = this.out.ackedOffset + this.out.queued;
    const done = new Promise<void>((resolve, reject) => this.waiters.push({ end, resolve, reject }));
    void this.pump();
    return done;
  }

  private async pump(): Promise<void> {
    if (this.pumping) return;
    this.pumping = true;
    try {
      while (this.out.queued > 0) {
        // With zero credit this sends an empty write, which the app holds until it has room.
        const chunk = this.out.peek(chunkLimit(this.negotiated.maxChunkBytes, this.credit));
        const sentAt = this.out.ackedOffset;
        const res = await this.bridge.call("stream.write", {
          stream: this.stream,
          offset: sentAt,
          data: encodeBase64(chunk),
          waitMs: this.waitMs,
        });
        if (res.offset < sentAt || res.offset > sentAt + chunk.length) {
          throw new BridgeError("DataError", `write ack ${res.offset} outside [${sentAt}, ${sentAt + chunk.length}]`);
        }
        this.out.ack(res.offset);
        this.credit = res.credit;
        if (chunk.length > 0) record(this.stats, chunk.length);
        while (this.waiters.length > 0 && (this.waiters[0] as { end: number }).end <= this.out.ackedOffset) {
          this.waiters.shift()?.resolve();
        }
      }
    } catch (err) {
      this.failure = err instanceof Error ? err : new Error(String(err));
      for (const w of this.waiters.splice(0)) w.reject(this.failure);
    } finally {
      this.pumping = false;
    }
  }
}

/** Pulls bytes from a native stream. The request offset acknowledges everything before it. */
export class StreamReader {
  readonly stats: ChunkStats = { messages: 0, bytes: 0, largest: 0 };
  private offset = 0;

  constructor(
    private readonly bridge: Caller,
    readonly stream: string,
    private readonly negotiated: Negotiated,
    private readonly waitMs: number,
  ) {}

  /**
   * One pull granting `credit` bytes. Returns what the app had buffered (coalesced up to the limit), or an
   * empty array if nothing arrived within the hold time.
   */
  async read(credit: number): Promise<Uint8Array> {
    const maxBytes = chunkLimit(this.negotiated.maxChunkBytes, credit);
    if (maxBytes === 0) throw new RangeError("read needs positive credit");
    const res = await this.bridge.call("stream.read", {
      stream: this.stream,
      offset: this.offset,
      maxBytes,
      waitMs: this.waitMs,
    });
    if (res.offset !== this.offset) {
      throw new BridgeError("DataError", `read reply at offset ${res.offset}, expected ${this.offset}`);
    }
    const bytes = decodeBase64(res.data);
    if (bytes.length > maxBytes) throw new BridgeError("DataError", `read reply exceeds ${maxBytes} bytes`);
    this.offset += bytes.length;
    if (bytes.length > 0) record(this.stats, bytes.length);
    return bytes;
  }
}
