import {
  BridgeError,
  CONTENT_PORT_NAME,
  MAX_CALLS_IN_FLIGHT,
  type CallReply,
  type CallRequest,
  isContentQuery,
  parseCallReply,
  parseCallRequest,
} from "../protocol";
import { HANDSHAKE_TYPE, type Handshake } from "../protocol/channel";
import { activationGate } from "./activation";

declare const __WEBSERIAL_DEV__: boolean;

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
  // Fails closed where UserActivation is missing.
  const gate = activationGate(() => (navigator as { userActivation?: UserActivation }).userActivation?.isActive === true);
  let background: browser.runtime.Port | null = null;

  // Ports this page holds open. Leaving the page closes them, as Chrome does. Safari may keep the page in the
  // back/forward cache with this script alive, so the background never sees the content port go away.
  const opened = new Set<string>();
  let closingCid = Number.MAX_SAFE_INTEGER;

  const toPage = (reply: CallReply): void => {
    const entry = inFlight.get(reply.cid);
    inFlight.delete(reply.cid);
    if (entry !== undefined && reply.type === "result") {
      const req = entry.request;
      if (req.type === "port.open") opened.add(req.body.port);
      else if (req.type === "port.close" || req.type === "port.forget") opened.delete(req.body.port);
    }
    page.postMessage(reply);
  };

  window.addEventListener("pagehide", () => {
    for (const port of opened) {
      // Ids from the top of the range never collide with the page's; the replies find no caller and are dropped.
      const request: CallRequest = { cid: closingCid--, type: "port.close", body: { port } };
      try {
        connect().postMessage(request);
      } catch (err) {
        console.warn("[webserial] closing a port on pagehide failed", err);
      }
    }
    opened.clear();
  });

  const fail = (cid: number, err: BridgeError): void => toPage({ cid, type: "error", error: err.toWire() });

  // Ids from the top of the range: the reply finds no caller and is dropped.
  const declareHeld = (port: browser.runtime.Port): void => {
    const held: CallRequest = { cid: closingCid--, type: "ports.held", body: { ports: [...opened].slice(0, 256) } };
    try {
      port.postMessage(held);
    } catch (err) {
      console.warn("[webserial] declaring open ports failed", err);
    }
  };

  const connect = (): browser.runtime.Port => {
    if (background !== null) return background;
    const port = browser.runtime.connect({ name: CONTENT_PORT_NAME });
    background = port;
    // A new background worker knows nothing of this page's open ports; tell it, so they still close when the
    // page goes away.
    if (opened.size > 0) declareHeld(port);
    port.onMessage.addListener((message) => {
      if (isContentQuery(message)) {
        // Proof of life for the background (it closes the ports of pages that stopped answering).
        declareHeld(port);
        return;
      }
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
    if (__WEBSERIAL_DEV__) {
      // Dev calls (background/probe.ts and friends): relayed as is; release builds drop this branch.
      const m = event.data as { cid?: unknown; type?: unknown } | null;
      if (typeof m?.type === "string" && m.type.startsWith("dev.") && typeof m.cid === "number" && !inFlight.has(m.cid)) {
        inFlight.set(m.cid, { request: m as CallRequest, resends: MAX_RESENDS });
        connect().postMessage(m);
        return;
      }
    }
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
    if (request.type === "ports.held") {
      // The content script's own message; a page has no business sending it.
      const error = new BridgeError("DataError", "ports.held is not a page call").toWire();
      page.postMessage({ cid: request.cid, type: "error", error } satisfies CallReply);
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
    const denied = gate(request);
    if (denied !== null) {
      page.postMessage({ cid: request.cid, type: "error", error: denied.toWire() } satisfies CallReply);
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

/** True unless this is a cross-origin frame (which the background refuses anyway; ADR 0009). */
function sameOriginAsTop(): boolean {
  try {
    return window.top === window || window.top?.origin === self.origin;
  } catch {
    return false;
  }
}

/**
 * Asks the background whether the user excepted this plain-HTTP origin in the app (ADR 0002). The background
 * decides from browser-asserted sender metadata, not from anything this page could influence.
 */
function insecureOriginAllowed(): Promise<boolean> {
  return new Promise((resolve) => {
    const port = browser.runtime.connect({ name: CONTENT_PORT_NAME });
    const done = (allowed: boolean): void => {
      port.disconnect();
      resolve(allowed);
    };
    port.onMessage.addListener((message) => {
      try {
        done(parseCallReply(message).type === "result");
      } catch {
        done(false);
      }
    });
    port.onDisconnect.addListener(() => resolve(false));
    port.postMessage({ cid: 1, type: "info", body: {} } satisfies CallRequest);
  });
}

// Opaque origins (sandboxed frames, data:) never get the bridge. Secure contexts get it synchronously at
// document_start; plain-HTTP pages only after the background confirms an explicit exception (ADR 0002).
if (self.origin !== "null") {
  if (window.isSecureContext) {
    start();
  } else if (sameOriginAsTop()) {
    void insecureOriginAllowed().then((allowed) => {
      if (allowed) start();
    });
  }
}
