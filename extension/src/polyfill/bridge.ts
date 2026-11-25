import {
  BridgeError,
  type CallBody,
  type CallReply,
  type CallResult,
  type CallType,
  parseCallReply,
  parseCallResult,
  timeoutFor,
} from "../protocol";

// Retries happen below us (content script resends, background retries); this is only a backstop so a
// page call can never hang forever if every layer below loses it.
const DEADLINE_FACTOR = 10;

interface Waiter {
  type: CallType;
  resolve: (body: unknown) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

/** The polyfill's end of the page channel: typed request/response calls over the handshake MessagePort. */
export class PageBridge {
  private nextCid = 1;
  private readonly waiters = new Map<number, Waiter>();

  constructor(private readonly port: MessagePort) {
    port.onmessage = (event: MessageEvent<unknown>) => this.onReply(event.data);
  }

  call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>> {
    const cid = this.nextCid++;
    return new Promise((resolve, reject) => {
      const deadline = timeoutFor(type, body) * DEADLINE_FACTOR;
      const timer = setTimeout(() => {
        this.waiters.delete(cid);
        reject(new BridgeError("TimeoutError", `${type} got no reply within ${deadline} ms`));
      }, deadline);
      this.waiters.set(cid, { type, resolve: resolve as (b: unknown) => void, reject, timer });
      this.port.postMessage({ cid, type, body });
    });
  }

  private onReply(data: unknown): void {
    let reply: CallReply;
    try {
      reply = parseCallReply(data);
    } catch (err) {
      console.warn("[webserial] malformed reply on page channel", err);
      return;
    }
    const waiter = this.waiters.get(reply.cid);
    if (waiter === undefined) return;
    this.waiters.delete(reply.cid);
    clearTimeout(waiter.timer);
    if (reply.type === "error") {
      waiter.reject(new BridgeError(reply.error.name, reply.error.message));
      return;
    }
    try {
      waiter.resolve(parseCallResult(waiter.type, reply.body));
    } catch (err) {
      waiter.reject(new BridgeError("DataError", `malformed ${waiter.type} result: ${String(err)}`));
    }
  }
}
