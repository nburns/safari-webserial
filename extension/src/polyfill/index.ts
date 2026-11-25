import { isHandshake } from "../protocol/channel";
import { PageBridge } from "./bridge";
import { installDevHooks } from "./dev";

declare const __WEBSERIAL_DEV__: boolean;

// Runs in the page's MAIN world at document_start, before any page script. Claims the content script's
// handshake and keeps the channel port private to this closure. navigator.serial lands in M4.
function claimChannel(onPort: (port: MessagePort, nonce: string) => void): void {
  const listener = (event: MessageEvent<unknown>): void => {
    if (event.source !== window || !isHandshake(event.data, event.ports)) return;
    event.stopImmediatePropagation();
    window.removeEventListener("message", listener, true);
    onPort(event.ports[0] as MessagePort, event.data.nonce);
  };
  window.addEventListener("message", listener, true);
}

if (window.isSecureContext) {
  claimChannel((port, nonce) => {
    const bridge = new PageBridge(port);
    if (__WEBSERIAL_DEV__) installDevHooks(bridge, nonce);
  });
}
