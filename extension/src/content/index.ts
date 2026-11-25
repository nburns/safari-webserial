import {
  BridgeError,
  CONTENT_PORT_NAME,
  MAX_CALLS_IN_FLIGHT,
  type CallReply,
  type CallRequest,
  parseCallReply,
  parseCallRequest,
} from "../protocol";
import { HANDSHAKE_TYPE, type Handshake } from "../protocol/channel";

// Resends after the background worker is torn down mid-request (ADR 0005); calls are idempotent.
const MAX_RESENDS = 2;

interface InFlight {
  request: CallRequest;
  resends: number;
}

function randomNonce(): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

function start(): void {
  const channel = new MessageChannel();
  const page = channel.port1;
  const inFlight = new Map<number, InFlight>();
  let background: browser.runtime.Port | null = null;

  const toPage = (reply: CallReply): void => {
    inFlight.delete(reply.cid);
    page.postMessage(reply);
  };

  const fail = (cid: number, err: BridgeError): void => toPage({ cid, type: "error", error: err.toWire() });

  const connect = (): browser.runtime.Port => {
    if (background !== null) return background;
    const port = browser.runtime.connect({ name: CONTENT_PORT_NAME });
    background = port;
    port.onMessage.addListener((message) => {
      let reply: CallReply;
      try {
        reply = parseCallReply(message);
      } catch (err) {
        console.warn("[webserial] malformed reply from background", err);
        return;
      }
      if (inFlight.has(reply.cid)) toPage(reply);
    });
    port.onDisconnect.addListener(() => {
      if (background === port) background = null;
      const orphans = [...inFlight.values()];
      for (const entry of orphans) {
        if (entry.resends >= MAX_RESENDS) {
          fail(entry.request.cid, new BridgeError("NetworkError", "extension background unavailable"));
        } else {
          entry.resends++;
          send(entry);
        }
      }
    });
    return port;
  };

  const send = (entry: InFlight): void => {
    try {
      connect().postMessage(entry.request);
    } catch (err) {
      fail(entry.request.cid, new BridgeError("NetworkError", `cannot reach extension background: ${String(err)}`));
    }
  };

  page.onmessage = (event: MessageEvent<unknown>) => {
    let request: CallRequest;
    try {
      request = parseCallRequest(event.data);
    } catch (err) {
      const cid = (event.data as { cid?: unknown } | null)?.cid;
      if (typeof cid === "number" && Number.isSafeInteger(cid) && cid > 0 && !inFlight.has(cid)) {
        fail(cid, new BridgeError("DataError", String(err)));
      }
      return;
    }
    if (inFlight.has(request.cid)) {
      // Not via fail(): that would also forget the original call with this id.
      const error = new BridgeError("DataError", `duplicate call id ${request.cid}`).toWire();
      page.postMessage({ cid: request.cid, type: "error", error } satisfies CallReply);
      return;
    }
    if (inFlight.size >= MAX_CALLS_IN_FLIGHT) {
      fail(request.cid, new BridgeError("InvalidStateError", "too many calls in flight"));
      return;
    }
    const entry: InFlight = { request, resends: 0 };
    inFlight.set(request.cid, entry);
    send(entry);
  };

  // The polyfill (MAIN world, also document_start) claims the first handshake and stops its propagation.
  // No page script has run yet, so none can have registered a listener ahead of it.
  const handshake: Handshake = { type: HANDSHAKE_TYPE, nonce: randomNonce() };
  window.postMessage(handshake, location.origin, [channel.port2]);
}

// Secure contexts only (ADR 0002). Opaque origins (sandboxed frames, data:) never get the bridge.
if (window.isSecureContext && location.origin !== "null") start();
