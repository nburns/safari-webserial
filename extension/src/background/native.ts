import {
  BridgeError,
  EXTENSION_MAX_CHUNK_BYTES,
  PROTOCOL_VERSION,
  type NativeBody,
  type NativeReply,
  type NativeResult,
  type NativeType,
  type Negotiated,
  nativeTypeNeedsOrigin,
  parseNativeReply,
  parseNativeResult,
  timeoutFor,
} from "../protocol";
import type { TokenBucket } from "./rate";

export const MAX_ATTEMPTS = 3;
const RETRY_BACKOFF_MS = 250;

/** Lost or unanswered request; safe to resend because every native request is idempotent. */
class Retryable extends Error {}

interface Conn {
  port: browser.runtime.Port;
  negotiated: Promise<Negotiated>;
  pending: Map<number, Pending>;
  closed: boolean;
}

interface Pending {
  type: NativeType;
  resolve: (body: unknown) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

export interface NativeLinkOptions {
  connect: () => browser.runtime.Port;
  bucket: TokenBucket;
  /** The bucket lane for a page origin: its site, so subdomains share one fair share (ADR 0013). */
  laneOf?: (origin: string) => string;
  log?: (message: string) => void;
}

/**
 * The background's side of the native leg. Opens the connectNative port on demand, negotiates with hello,
 * and gives every request a sequence id, a timeout, and bounded retries (ADR 0006). Holds no session state:
 * if the worker dies, a fresh instance reconnects and the app's offsets make resent requests idempotent.
 */
export class NativeLink {
  private conn: Conn | null = null;
  private nextId = 1;
  /** Native ports opened so far; each one after the first means Safari dropped the previous (dev probe). */
  portsOpened = 0;
  private readonly log: (message: string) => void;

  constructor(private readonly opts: NativeLinkOptions) {
    this.log = opts.log ?? ((m) => console.warn(`[webserial] ${m}`));
  }

  negotiated(): Promise<Negotiated> {
    return this.withRetries("hello", () => this.ready().negotiated);
  }

  request<T extends NativeType>(type: T, body: NativeBody<T>, origin: string | null): Promise<NativeResult<T>> {
    return this.withRetries(type, async () => {
      const conn = this.ready();
      await conn.negotiated;
      await this.opts.bucket.take(origin === null ? "" : (this.opts.laneOf?.(origin) ?? origin));
      return (await this.send(conn, type, body, origin)) as NativeResult<T>;
    });
  }

  /**
   * One attempt, unpaced and never retried: for the dev rate probe (ADR 0013), which must see Safari's
   * losses instead of having the bucket prevent them and retries hide them. Resolves with the round trip.
   */
  async probeOnce(type: NativeType, body: unknown, origin: string | null): Promise<number> {
    const conn = this.ready();
    await conn.negotiated;
    const t0 = performance.now();
    await this.send(conn, type, body, origin);
    return performance.now() - t0;
  }

  /** Runs `attempt` until it succeeds, fails definitively, or exhausts MAX_ATTEMPTS lost tries. */
  private async withRetries<R>(label: string, attempt: () => Promise<R>): Promise<R> {
    for (let n = 1; ; n++) {
      try {
        return await attempt();
      } catch (err) {
        if (!(err instanceof Retryable)) throw err;
        if (n >= MAX_ATTEMPTS) {
          throw new BridgeError("NetworkError", `native request ${label} failed after ${n} attempts: ${err.message}`);
        }
        this.log(`retrying ${label} (attempt ${n} failed: ${err.message})`);
        await new Promise((r) => setTimeout(r, RETRY_BACKOFF_MS * n));
      }
    }
  }

  private ready(): Conn {
    if (this.conn !== null && !this.conn.closed) return this.conn;
    const port = this.opts.connect();
    this.portsOpened++;
    const conn: Conn = { port, negotiated: Promise.resolve() as never, pending: new Map(), closed: false };
    this.conn = conn;
    port.onMessage.addListener((message) => this.onMessage(conn, message));
    port.onDisconnect.addListener((p) => {
      const reason = p.error?.message ?? browser.runtime.lastError?.message ?? "disconnected";
      this.close(conn, new Retryable(`native port closed: ${reason}`));
    });
    conn.negotiated = this.opts.bucket
      .take()
      .then(() => this.send(conn, "hello", { maxChunkBytes: EXTENSION_MAX_CHUNK_BYTES }, null))
      .then((result) => {
        const negotiated = result as Negotiated;
        if (negotiated.maxChunkBytes > EXTENSION_MAX_CHUNK_BYTES) {
          throw new BridgeError("DataError", `app negotiated ${negotiated.maxChunkBytes} > our ceiling`);
        }
        return negotiated;
      });
    conn.negotiated.catch((err: unknown) => {
      // A connection that cannot say hello is useless; drop it so the next request starts over.
      this.log(`hello failed: ${String(err)}`);
      this.close(conn, new Retryable("hello failed"));
      port.disconnect();
    });
    return conn;
  }

  private send(conn: Conn, type: NativeType, body: unknown, origin: string | null): Promise<unknown> {
    if (conn.closed) return Promise.reject(new Retryable("native port closed"));
    const id = this.nextId++;
    const message =
      nativeTypeNeedsOrigin(type) && origin !== null
        ? { v: PROTOCOL_VERSION, id, type, origin, body }
        : { v: PROTOCOL_VERSION, id, type, body };
    return new Promise((resolve, reject) => {
      const timeoutMs = timeoutFor(type, body);
      const timer = setTimeout(() => {
        conn.pending.delete(id);
        reject(new Retryable(`no reply to ${type} #${id} within ${timeoutMs} ms`));
      }, timeoutMs);
      conn.pending.set(id, { type, resolve, reject, timer });
      try {
        conn.port.postMessage(message);
      } catch (err) {
        clearTimeout(timer);
        conn.pending.delete(id);
        reject(new Retryable(`postMessage failed: ${String(err)}`));
      }
    });
  }

  private onMessage(conn: Conn, message: unknown): void {
    let reply: NativeReply;
    try {
      reply = parseNativeReply(message);
    } catch (err) {
      this.log(`dropping malformed native reply: ${String(err)}`);
      return;
    }
    const pending = conn.pending.get(reply.id);
    if (pending === undefined) {
      // Reply to a request that already timed out and was resent; the resend gets its own reply.
      this.log(`late reply #${reply.id} ignored`);
      return;
    }
    conn.pending.delete(reply.id);
    clearTimeout(pending.timer);
    if (reply.type === "error") {
      pending.reject(new BridgeError(reply.error.name, reply.error.message));
      return;
    }
    try {
      pending.resolve(parseNativeResult(pending.type, reply.body));
    } catch (err) {
      pending.reject(new BridgeError("DataError", `malformed ${pending.type} result: ${String(err)}`));
    }
  }

  private close(conn: Conn, reason: Retryable): void {
    if (conn.closed) return;
    conn.closed = true;
    if (this.conn === conn) this.conn = null;
    for (const pending of conn.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(reason);
    }
    conn.pending.clear();
  }
}
