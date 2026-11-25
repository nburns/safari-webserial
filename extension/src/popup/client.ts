import {
  BridgeError,
  UI_PORT_NAME,
  type CallReply,
  type UiBody,
  type UiResult,
  type UiType,
  parseCallReply,
  parseUiResult,
} from "../protocol";

interface Waiting {
  type: UiType;
  resolve: (body: unknown) => void;
  reject: (err: Error) => void;
}

/**
 * The popup's end of its port to the background. Replies are validated like any other hop. If the background
 * worker restarts, in-flight calls fail with NetworkError and the next call reconnects; chooser session
 * tokens live in the app, so they survive it.
 */
export class UiClient {
  private port: browser.runtime.Port | null = null;
  private nextCid = 1;
  private readonly waiting = new Map<number, Waiting>();

  constructor(private readonly connect: () => browser.runtime.Port = () => browser.runtime.connect({ name: UI_PORT_NAME })) {}

  call<T extends UiType>(type: T, body: UiBody<T>): Promise<UiResult<T>> {
    const cid = this.nextCid++;
    return new Promise((resolve, reject) => {
      this.waiting.set(cid, { type, resolve: resolve as (body: unknown) => void, reject });
      try {
        this.ready().postMessage({ cid, type, body });
      } catch (err) {
        this.waiting.delete(cid);
        reject(new BridgeError("NetworkError", `cannot reach the extension background: ${String(err)}`));
      }
    });
  }

  private ready(): browser.runtime.Port {
    if (this.port !== null) return this.port;
    const port = this.connect();
    this.port = port;
    port.onMessage.addListener((message) => this.onMessage(message));
    port.onDisconnect.addListener(() => {
      if (this.port === port) this.port = null;
      for (const w of this.waiting.values()) w.reject(new BridgeError("NetworkError", "extension background restarted"));
      this.waiting.clear();
    });
    return port;
  }

  private onMessage(message: unknown): void {
    let reply: CallReply;
    try {
      reply = parseCallReply(message);
    } catch (err) {
      console.warn("[webserial] malformed reply from background", err);
      return;
    }
    const w = this.waiting.get(reply.cid);
    if (w === undefined) return;
    this.waiting.delete(reply.cid);
    if (reply.type === "error") {
      w.reject(new BridgeError(reply.error.name, reply.error.message));
      return;
    }
    try {
      w.resolve(parseUiResult(w.type, reply.body));
    } catch (err) {
      w.reject(new BridgeError("DataError", `malformed ${w.type} result: ${String(err)}`));
    }
  }
}
