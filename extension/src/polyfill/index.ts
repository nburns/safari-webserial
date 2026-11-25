import { BridgeError, type CallBody, type CallResult, type CallType } from "../protocol";
import { isHandshake } from "../protocol/channel";
import { PageBridge } from "./bridge";
import { BridgeTransport, type Caller } from "./bridge-transport";
import { installDevHooks } from "./dev";
import { install } from "./serial";

declare const __WEBSERIAL_DEV__: boolean;

/** How long a call may wait for the content script's channel before failing (it normally arrives at once). */
const CHANNEL_WAIT_MS = 10_000;

// Runs in the page's MAIN world at document_start, before any page script. Claims the content script's
// handshake and keeps the channel port private to this closure.
function claimChannel(onPort: (port: MessagePort, nonce: string) => void): void {
  const listener = (event: MessageEvent<unknown>): void => {
    if (event.source !== window || !isHandshake(event.data, event.ports)) return;
    event.stopImmediatePropagation();
    window.removeEventListener("message", listener, true);
    onPort(event.ports[0] as MessagePort, event.data.nonce);
  };
  window.addEventListener("message", listener, true);
}

/** A Caller usable before the channel arrives: calls wait for it, and fail if it never comes. */
class DeferredCaller implements Caller {
  private bridge: PageBridge | null = null;
  private readonly waiting = new Set<(bridge: PageBridge) => void>();

  attach(bridge: PageBridge): void {
    this.bridge = bridge;
    for (const resolve of [...this.waiting]) resolve(bridge);
    this.waiting.clear();
  }

  async call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>> {
    const bridge = this.bridge ?? (await this.whenAttached());
    return bridge.call(type, body);
  }

  private whenAttached(): Promise<PageBridge> {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.waiting.delete(done);
        reject(new BridgeError("NetworkError", "The Web Serial extension is not available on this page."));
      }, CHANNEL_WAIT_MS);
      const done = (bridge: PageBridge): void => {
        clearTimeout(timer);
        resolve(bridge);
      };
      this.waiting.add(done);
    });
  }
}

// self.origin, not location.origin: a sandboxed frame keeps its URL's location.origin but has an opaque origin.
if (self.origin !== "null") {
  const caller = new DeferredCaller();
  // Before any page script runs, plain HTTP included: unlike the spec's [SecureContext], insecure pages get
  // navigator.serial too, and their chooser warns (ADR 0015, ADR 0012).
  install({ transport: new BridgeTransport(caller) });
  claimChannel((port, nonce) => {
    const bridge = new PageBridge(port);
    caller.attach(bridge);
    if (__WEBSERIAL_DEV__) installDevHooks(bridge, nonce);
  });
}
