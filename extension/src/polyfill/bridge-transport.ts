// The production SerialTransport: the extension bridge (docs/protocol.md). Reads are prefetched into a bounded
// page-side buffer and writes are coalesced, so stream throughput does not depend on one bridge round trip per
// chunk (ADR 0006's message budget); every byte still moves under credit-based flow control end to end.

import {
  BridgeError,
  MAX_KNOWN_PORTS,
  RECEIVE_ERROR_NAMES,
  type CallBody,
  type CallResult,
  type CallType,
  type Negotiated,
} from "../protocol";
import { decodeBase64, encodeBase64 } from "../protocol/base64";
import { OutboundBytes, chunkLimit } from "../protocol/flow";
import type {
  InputSignals,
  OpenOptions,
  OutputSignals,
  PortConnection,
  PortEvent,
  PortInfoRecord,
  PortRecord,
  SerialTransport,
  UsbFilter,
} from "./transport";

export interface Caller {
  call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>>;
}

/**
 * Bytes a port prefetches ahead of the page, and lets the page queue ahead of the app, at least. Larger
 * bufferSize values raise it. 64 KiB is ~0.7 s at 921600 baud: enough to cover a bridge round trip with room.
 */
export const MIN_STAGING_BYTES = 64 * 1024;

/** An idle open port still sends something this often, so the app does not close it as abandoned. */
export const KEEPALIVE_MS = 60_000;

/**
 * How long a write's attached read waits for the device's answer. Short, because the next write waits behind
 * it; writes are ~100 ms apart under ADR 0006's budget anyway, and a later answer arrives by a plain read.
 */
export const RIDER_WAIT_MS = 150;

/**
 * After a write's read returns, how long the next plain read waits for another write to ride on. A
 * command/response peer writes again within a few ms, which keeps such exchanges at one message each.
 */
export const RIDER_GRACE_MS = 25;

interface ReadAsk {
  offset: number;
  maxBytes: number;
  errorsSeen: number;
  generation: number;
}

function randomHex(): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

function asBridgeError(err: unknown): BridgeError {
  if (err instanceof BridgeError) return err;
  return new BridgeError("UnknownError", err instanceof Error ? err.message : String(err));
}

function isReceiveError(err: BridgeError): boolean {
  return (RECEIVE_ERROR_NAMES as readonly string[]).includes(err.errorName);
}

/**
 * Runs `fn` in a later task, once the current task's microtasks are done. A sink copies a large chunk one
 * bufferSize slice at a time (255 bytes by default); starting the pump at the first slice sends it alone and
 * makes the rest wait a whole write round trip, attached read hold included (M6 perf pass: +150 ms per esptool
 * flash block). A MessageChannel task, unlike setTimeout, is not throttled in background tabs.
 */
const nextTask: (fn: () => void) => void = (() => {
  let channel: MessageChannel | null = null;
  const queue: (() => void)[] = [];
  return (fn) => {
    if (channel === null) {
      channel = new MessageChannel();
      channel.port1.onmessage = () => queue.shift()?.();
      // Node (unit tests) would otherwise keep the process alive for the open port.
      (channel.port1 as { unref?: () => void }).unref?.();
    }
    queue.push(fn);
    channel.port2.postMessage(null);
  };
})();

const aborted = (): BridgeError => new BridgeError("AbortError", "The operation was aborted.");

/** One waiter list; `wait` resolves at the next `wake` or when `signal` aborts. */
class Signal {
  private waiters = new Set<() => void>();

  wake(): void {
    const all = [...this.waiters];
    this.waiters.clear();
    for (const w of all) w();
  }

  wait(signal?: AbortSignal): Promise<void> {
    return new Promise((resolve) => {
      const done = (): void => {
        this.waiters.delete(done);
        signal?.removeEventListener("abort", done);
        resolve();
      };
      this.waiters.add(done);
      signal?.addEventListener("abort", done, { once: true });
    });
  }
}

interface WatchedPort {
  info: PortInfoRecord;
  epoch: number;
  connected: boolean;
}

export class BridgeTransport implements SerialTransport {
  private negotiated: Promise<Negotiated> | null = null;
  private watching = false;

  constructor(
    private readonly bridge: Caller,
    private readonly log: (message: string, err?: unknown) => void = (m, e) => console.warn(`[webserial] ${m}`, e ?? ""),
  ) {}

  private info(): Promise<Negotiated> {
    if (this.negotiated === null) {
      const pending = this.bridge.call("info", {});
      this.negotiated = pending;
      pending.catch(() => {
        if (this.negotiated === pending) this.negotiated = null;
      });
    }
    return this.negotiated;
  }

  async getPorts(): Promise<PortRecord[]> {
    const { ports } = await this.bridge.call("serial.getPorts", {});
    return ports.map((p) => ({ id: p.port, info: p.info, connected: true }));
  }

  async requestPort(filters: UsbFilter[]): Promise<PortRecord> {
    const { maxWaitMs } = await this.info();
    const request = randomHex();
    // Held while the chooser is up, re-polled with the same id until the user decides (docs/protocol.md).
    for (;;) {
      const result = await this.bridge.call("serial.requestPort", { request, filters, waitMs: maxWaitMs });
      if (result.status === "granted") return { id: result.port, info: result.info, connected: true };
    }
  }

  async forget(port: string): Promise<void> {
    await this.bridge.call("port.forget", { port });
  }

  async open(port: string, options: OpenOptions): Promise<PortConnection> {
    const negotiated = await this.info();
    const stream = randomHex();
    const { credit } = await this.bridge.call("port.open", {
      port,
      stream,
      baudRate: options.baudRate,
      dataBits: options.dataBits,
      stopBits: options.stopBits,
      parity: options.parity,
      flowControl: options.flowControl,
    });
    return new BridgeConnection(this.bridge, port, stream, negotiated, credit, Math.max(options.bufferSize, MIN_STAGING_BYTES));
  }

  watch(listener: (event: PortEvent) => void): void {
    if (this.watching) return;
    this.watching = true;
    void this.watchLoop(listener);
  }

  /**
   * Long-polls serial.watch for the origin's granted ports. The first answer is the baseline. After that, a
   * known port that comes or goes is a connect or disconnect event; a port seen for the first time is a new
   * grant, which is not an event (Chrome fires none for requestPort). An epoch change while connected means the
   * device went and came back between polls.
   */
  private async watchLoop(listener: (event: PortEvent) => void): Promise<void> {
    let known: Map<string, WatchedPort> | null = null;
    let failures = 0;
    for (;;) {
      let ports: CallResult<"serial.watch">["ports"];
      try {
        const { maxWaitMs } = await this.info();
        const entries: [string, WatchedPort][] = known === null ? [] : [...known];
        const overflow = entries.length > MAX_KNOWN_PORTS;
        const knownList = entries
          .slice(0, MAX_KNOWN_PORTS)
          .map(([port, s]) => ({ port, epoch: s.epoch, connected: s.connected }));
        ({ ports } = await this.bridge.call("serial.watch", { known: knownList, waitMs: known === null ? 0 : maxWaitMs }));
        // More grants than one request may list: the app would answer at once every time, so poll instead.
        if (overflow) await new Promise((r) => setTimeout(r, maxWaitMs));
        failures = 0;
      } catch (err) {
        failures++;
        this.log("port watch failed; retrying", err);
        await new Promise((r) => setTimeout(r, Math.min(30_000, 500 * 2 ** Math.min(failures, 6))));
        continue;
      }
      const next = new Map<string, WatchedPort>(
        ports.map((p) => [p.port, { info: p.info, epoch: p.epoch, connected: p.connected }]),
      );
      if (known !== null) {
        const emit = (type: PortEvent["type"], id: string, s: WatchedPort): void => {
          listener({ type, port: { id, info: s.info, connected: type === "connect" } });
        };
        for (const [id, now] of next) {
          const before = known.get(id);
          if (before === undefined) continue;
          if (before.connected && !now.connected) emit("disconnect", id, now);
          else if (!before.connected && now.connected) emit("connect", id, now);
          else if (now.connected && now.epoch !== before.epoch) {
            emit("disconnect", id, now);
            emit("connect", id, now);
          }
        }
        for (const [id, before] of known) {
          if (!next.has(id) && before.connected) emit("disconnect", id, before);
        }
      }
      known = next;
    }
  }
}

class BridgeConnection implements PortConnection {
  private closed = false;
  private lastActivity = Date.now();
  private readonly keepalive: ReturnType<typeof setInterval>;

  // Receive side: bytes prefetched from the app, then at most one pending error.
  private rxChunks: Uint8Array[] = [];
  private rxSize = 0;
  private rxError: BridgeError | null = null;
  private rxOffset = 0;
  private errorsSeen = 0;
  private rxGeneration = 0;
  private rxPumping = false;
  private rxFlushing = false;
  /** Settles when the read attached to an in-flight write is answered; null when none is. */
  private rider: Promise<void> | null = null;
  private readonly rxChanged = new Signal();

  // Transmit side: bytes the page wrote that the app has not accepted yet.
  private out = new OutboundBytes();
  private txGeneration = 0;
  private txPumping = false;
  private txScheduled = false;
  private txFlushing = false;
  private txFailure: BridgeError | null = null;
  private readonly txChanged = new Signal();

  constructor(
    private readonly bridge: Caller,
    private readonly port: string,
    private readonly stream: string,
    private readonly negotiated: Negotiated,
    private credit: number,
    /** Prefetch limit and write backlog limit, in bytes. */
    private readonly staging: number,
  ) {
    this.keepalive = setInterval(() => this.keepAlive(), KEEPALIVE_MS);
    void this.rxPump();
  }

  private call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>> {
    this.lastActivity = Date.now();
    return this.bridge.call(type, body);
  }

  private keepAlive(): void {
    if (this.closed || Date.now() - this.lastActivity < KEEPALIVE_MS) return;
    // An empty write with no hold: touches the stream and changes nothing.
    this.call("stream.write", { stream: this.stream, offset: this.out.ackedOffset, data: "", waitMs: 0 }).catch(() => undefined);
  }

  // Receive.

  private readWanted(): boolean {
    return !this.closed && !this.rxFlushing && this.rxError === null && this.rxSize < this.staging;
  }

  private nextRead(): ReadAsk {
    return {
      offset: this.rxOffset,
      maxBytes: chunkLimit(this.negotiated.maxChunkBytes, this.staging - this.rxSize),
      errorsSeen: this.errorsSeen,
      generation: this.rxGeneration,
    };
  }

  private async rxPump(): Promise<void> {
    if (this.rxPumping) return;
    this.rxPumping = true;
    try {
      while (this.readWanted()) {
        if (this.rider !== null) {
          // A plain read now would cut the write's read short (the app keeps only the newest read waiting).
          await this.rider;
          await new Promise((resolve) => setTimeout(resolve, RIDER_GRACE_MS));
          continue;
        }
        const ask = this.nextRead();
        let result: CallResult<"stream.read">;
        try {
          result = await this.call("stream.read", {
            stream: this.stream,
            offset: ask.offset,
            maxBytes: ask.maxBytes,
            waitMs: this.negotiated.maxWaitMs,
            errorsSeen: ask.errorsSeen,
          });
        } catch (err) {
          this.readFailed(ask, asBridgeError(err));
          continue;
        }
        this.readDone(ask, result);
      }
    } finally {
      this.rxPumping = false;
    }
  }

  /** Takes a read reply. Two reads can be answered from the same offset (a plain one and a write's), so
   * only bytes past what is already held are new; the app keeps unacknowledged bytes, so they agree. */
  private readDone(ask: ReadAsk, result: CallResult<"stream.read">): void {
    if (this.closed || ask.generation !== this.rxGeneration || this.rxError !== null) return;
    const bytes = decodeBase64(result.data);
    if (result.offset !== ask.offset || bytes.length > ask.maxBytes || ask.offset > this.rxOffset) {
      this.rxError = new BridgeError("NetworkError", `read reply at ${result.offset}+${bytes.length}, asked ${ask.offset}+${ask.maxBytes}`);
    } else {
      const fresh = bytes.subarray(Math.min(bytes.length, this.rxOffset - ask.offset));
      if (fresh.length > 0) {
        this.rxChunks.push(fresh);
        this.rxSize += fresh.length;
        this.rxOffset += fresh.length;
      }
      if (result.receiveError !== undefined && result.receiveError.index > this.errorsSeen) {
        this.errorsSeen = result.receiveError.index;
        this.rxError = new BridgeError(result.receiveError.name, result.receiveError.message);
      }
    }
    this.rxChanged.wake();
  }

  private readFailed(ask: ReadAsk, error: BridgeError): void {
    if (this.closed || ask.generation !== this.rxGeneration || this.rxError !== null) return;
    this.rxError = error;
    this.rxChanged.wake();
  }

  private take(max: number): Uint8Array {
    const n = Math.min(max, this.rxSize);
    const first = this.rxChunks[0] as Uint8Array;
    let out: Uint8Array;
    if (first.length >= n) {
      out = first.subarray(0, n);
      if (first.length === n) this.rxChunks.shift();
      else this.rxChunks[0] = first.subarray(n);
    } else {
      out = new Uint8Array(n);
      let filled = 0;
      while (filled < n) {
        const chunk = this.rxChunks[0] as Uint8Array;
        const part = Math.min(chunk.length, n - filled);
        out.set(chunk.subarray(0, part), filled);
        filled += part;
        if (part === chunk.length) this.rxChunks.shift();
        else this.rxChunks[0] = chunk.subarray(part);
      }
    }
    this.rxSize -= n;
    // Copied, so the page owns (and may transfer or detach) a buffer of exactly these bytes.
    return out.slice();
  }

  async read(maxBytes: number, signal: AbortSignal): Promise<Uint8Array> {
    for (;;) {
      if (signal.aborted) throw aborted();
      if (this.rxSize > 0) {
        const bytes = this.take(maxBytes);
        void this.rxPump();
        return bytes;
      }
      const error = this.rxError;
      if (error !== null) {
        // A receive error is delivered once and reading goes on after it; anything else is final.
        if (isReceiveError(error)) {
          this.rxError = null;
          void this.rxPump();
        }
        throw error;
      }
      if (this.closed) throw new BridgeError("InvalidStateError", "The port is closed.");
      void this.rxPump();
      await this.rxChanged.wait(signal);
    }
  }

  async discardInput(): Promise<void> {
    this.rxGeneration++;
    this.rxFlushing = true;
    this.rxChunks = [];
    this.rxSize = 0;
    if (this.rxError !== null && isReceiveError(this.rxError)) this.rxError = null;
    try {
      const result = await this.call("port.flushInput", { port: this.port });
      this.rxOffset = Math.max(this.rxOffset, result.offset);
      this.errorsSeen = Math.max(this.errorsSeen, result.errorsSeen);
    } finally {
      this.rxFlushing = false;
      this.rxChanged.wake();
      void this.rxPump();
    }
  }

  // Transmit.

  /** Starts the pump after the producer has queued everything it writes in this task (see nextTask). */
  private scheduleTxPump(): void {
    if (this.txPumping || this.txScheduled) return;
    this.txScheduled = true;
    nextTask(() => {
      this.txScheduled = false;
      void this.txPump();
    });
  }

  private async txPump(): Promise<void> {
    if (this.txPumping) return;
    this.txPumping = true;
    try {
      while (!this.closed && !this.txFlushing && this.txFailure === null && this.out.queued > 0) {
        const generation = this.txGeneration;
        const out = this.out;
        // With no credit this is an empty write, which the app holds until it has room.
        const chunk = out.peek(chunkLimit(this.negotiated.maxChunkBytes, this.credit));
        const sentAt = out.ackedOffset;
        // The device's answer to these bytes can come back on this message: one message per exchange.
        const ask = chunk.length > 0 && this.readWanted() ? this.nextRead() : null;
        let result: CallResult<"stream.write">;
        const sending = this.call("stream.write", {
          stream: this.stream,
          offset: sentAt,
          data: encodeBase64(chunk),
          ...(ask === null
            ? { waitMs: this.negotiated.maxWaitMs }
            : { waitMs: RIDER_WAIT_MS, read: { offset: ask.offset, maxBytes: ask.maxBytes, errorsSeen: ask.errorsSeen } }),
        });
        if (ask !== null) {
          const rider = sending.then(
            () => undefined,
            () => undefined,
          );
          this.rider = rider;
          void rider.then(() => {
            if (this.rider === rider) this.rider = null;
          });
        }
        try {
          result = await sending;
          if (ask !== null) {
            if (result.read !== undefined) this.readDone(ask, result.read);
            else if (result.readError !== undefined) this.readFailed(ask, new BridgeError(result.readError.name, result.readError.message));
          }
        } catch (err) {
          if (this.closed || generation !== this.txGeneration) continue;
          this.txFailure = asBridgeError(err);
          this.txChanged.wake();
          return;
        }
        if (this.closed || generation !== this.txGeneration) continue;
        if (result.offset < sentAt || result.offset > sentAt + chunk.length) {
          this.txFailure = new BridgeError("NetworkError", `write ack ${result.offset} outside [${sentAt}, ${sentAt + chunk.length}]`);
        } else {
          out.ack(result.offset);
          this.credit = result.credit;
        }
        this.txChanged.wake();
      }
    } finally {
      this.txPumping = false;
    }
  }

  private async untilTx(ready: () => boolean, signal?: AbortSignal): Promise<void> {
    for (;;) {
      if (this.txFailure !== null) throw this.txFailure;
      if (signal?.aborted) throw aborted();
      if (this.closed) throw new BridgeError("InvalidStateError", "The port is closed.");
      if (ready()) return;
      await this.txChanged.wait(signal);
    }
  }

  async write(bytes: Uint8Array, signal: AbortSignal): Promise<void> {
    if (this.txFailure !== null) throw this.txFailure;
    if (this.closed) throw new BridgeError("InvalidStateError", "The port is closed.");
    const out = this.out;
    out.push(bytes);
    this.scheduleTxPump();
    // Spec: a write may resolve once its chunk is stored for coalescing. Up to `staging` bytes may wait here.
    await this.untilTx(() => this.out !== out || out.queued <= this.staging, signal);
  }

  async drain(): Promise<void> {
    await this.untilTx(() => this.out.queued === 0);
    for (;;) {
      const { drained } = await this.call("port.drain", {
        port: this.port,
        offset: this.out.ackedOffset,
        waitMs: this.negotiated.maxWaitMs,
      });
      if (drained) return;
      if (this.closed) throw new BridgeError("InvalidStateError", "The port is closed.");
    }
  }

  async discardOutput(): Promise<void> {
    this.txGeneration++;
    this.txFlushing = true;
    // Every byte this side ever queued: the app must never send any of it that it has not taken yet.
    const end = this.out.ackedOffset + this.out.queued;
    try {
      const result = await this.call("port.flushOutput", { port: this.port, offset: end });
      this.out = new OutboundBytes(result.offset);
      if (this.txFailure !== null && this.txFailure.errorName !== "NetworkError") this.txFailure = null;
    } finally {
      this.txFlushing = false;
      this.txChanged.wake();
    }
  }

  // Control.

  async setSignals(signals: OutputSignals): Promise<void> {
    await this.call("port.setSignals", { port: this.port, ...signals });
  }

  getSignals(): Promise<InputSignals> {
    return this.call("port.getSignals", { port: this.port });
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    clearInterval(this.keepalive);
    this.rxChanged.wake();
    this.txChanged.wake();
    await this.call("port.close", { port: this.port });
  }
}
