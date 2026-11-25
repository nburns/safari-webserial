import {
  BridgeError,
  CONTENT_PORT_NAME,
  MAX_CALLS_IN_FLIGHT,
  UI_PORT_NAME,
  type CallRequest,
  type CallReply,
  type ContentQuery,
  type NativeBody,
  parseCallRequest,
} from "../protocol";
import { InsecureExceptions } from "./exceptions";
import { NativeLink } from "./native";
import { crossOriginFrameError, senderOrigin } from "./origin";
import { PageRegistry } from "./pages";
import { isProbeSpec, nativeRateProbe } from "./probe";
import { TokenBucket } from "./rate";
import { PublicSuffixList, siteOf } from "./site";
import { ChooserTracker, isPopupSender, serveUiPort } from "./ui";
import suffixRules from "../../../third_party/psl/public_suffix_rules.txt";

declare const __WEBSERIAL_DEV__: boolean;

const NATIVE_APP_ID = "io.burns.WebSerial";

// 20 messages/s sustained, two thirds of where Safari starts dropping requests (~30/s), with a burst of 30
// (bursts of 150 were lossless); measured with the dev rate probe (ADR 0013).
const bucket = new TokenBucket(30, 20);
const suffixes = new PublicSuffixList(suffixRules);
const link = new NativeLink({
  connect: () => browser.runtime.connectNative(NATIVE_APP_ID),
  bucket,
  laneOf: (origin) => siteOf(origin, suffixes),
});
const exceptions = new InsecureExceptions(() => link.request("config", {}, null));
const tracker = new ChooserTracker((tabId, waiting) => {
  browser.action.setBadgeText({ tabId, text: waiting ? "1" : "" }).catch((err: unknown) => console.warn("[webserial] badge", err));
});

/**
 * A new gesture-initiated requestPort (the content script admitted it) opens the popup chooser, as Chrome
 * opens its chooser. Safari allows openPopup() without a gesture (ADR 0011); if it fails anyway, the badge
 * stays on the tab and the request waits for the user to click the toolbar button.
 */
function chooserRequested(): void {
  browser.action.openPopup().catch((err: unknown) => console.warn("[webserial] openPopup failed; badge only", err));
}

async function handle(req: CallRequest, origin: string, tabId: number | undefined): Promise<unknown> {
  if (req.type === "info") return link.negotiated();
  if (req.type === "ports.held") return {};
  if (req.type !== "serial.requestPort") {
    // Every call other than info maps 1:1 onto the native request of the same name and body.
    return link.request(req.type, req.body as NativeBody<typeof req.type>, origin);
  }
  const request = req.body.request;
  if (tracker.note(tabId, origin, request)) chooserRequested();
  try {
    const result = await link.request("serial.requestPort", req.body, origin);
    if (result.status === "granted") tracker.settle(origin, request);
    return result;
  } catch (err) {
    tracker.settle(origin, request);
    throw err;
  }
}

/** Why this frame may not use Web Serial, or null. Checked per call so exception changes apply. */
async function accessError(sender: browser.runtime.MessageSender | undefined, origin: string): Promise<BridgeError | null> {
  const frame = crossOriginFrameError(sender, origin);
  if (frame !== null) return frame;
  // Secure contexts only (ADR 0002), unless the user excepted this plain-HTTP origin in the app.
  return (await exceptions.allows(origin)) ? null : new BridgeError("SecurityError", "Web Serial requires a secure context");
}

function toWire(cid: number, err: unknown): CallReply {
  if (err instanceof BridgeError) return { cid, type: "error", error: err.toWire() };
  console.error("[webserial] unexpected error", err);
  return { cid, type: "error", error: { name: "UnknownError", message: "internal error" } };
}

// How long a page has to answer ports.query before its ports are closed as abandoned.
const PAGE_PROBE_MS = 2000;
const pages = new PageRegistry();
browser.tabs.onRemoved.addListener((tabId) => pages.tabClosed(tabId));
browser.tabs.onUpdated.addListener((tabId, change) => {
  if (change.status === "loading") pages.tabNavigated(tabId);
});

browser.runtime.onConnect.addListener((port) => {
  if (port.name === UI_PORT_NAME) {
    if (!isPopupSender(port.sender, browser.runtime.id, browser.runtime.getURL("popup.html"))) {
      console.warn("[webserial] rejecting ui port not opened by the popup");
      port.disconnect();
      return;
    }
    serveUiPort(port, { link, tracker, exceptionsChanged: () => exceptions.invalidate() });
    return;
  }
  if (port.name !== CONTENT_PORT_NAME) {
    port.disconnect();
    return;
  }
  let origin: string;
  try {
    origin = senderOrigin(port.sender, browser.runtime.id);
  } catch (err) {
    console.warn("[webserial] rejecting content port", err);
    port.disconnect();
    return;
  }
  let open = true;
  let inFlight = 0;
  // requestPort ids seen on this port: the page went away when it disconnects, so its badge goes too.
  const requests = new Set<string>();
  // Ports this page opened. When the page goes away its ports close at once, as in Chrome, rather than at the
  // app's idle sweep; a reload can then reopen them. A worker restart forgets these, leaving the idle sweep.
  const opened = new Set<string>();
  let lastHeard = performance.now();
  const page = {
    tabId: port.sender?.tab?.id,
    frameId: port.sender?.frameId,
    probe: () => {
      const asked = performance.now();
      reply({ type: "ports.query" });
      setTimeout(() => {
        if (!open || lastHeard >= asked || opened.size === 0) return;
        console.info("[webserial] a page with open ports stopped answering; closing them");
        pages.remove(page);
        page.release();
      }, PAGE_PROBE_MS);
    },
    release: () => {
      for (const handle of opened) {
        link.request("port.close", { port: handle }, origin).catch((err: unknown) => {
          console.warn("[webserial] closing a departed page's port failed", err);
        });
      }
      opened.clear();
    },
  };
  pages.add(page);
  port.onDisconnect.addListener(() => {
    open = false;
    pages.remove(page);
    for (const request of requests) tracker.settle(origin, request);
    page.release();
  });
  const reply = (message: CallReply | ContentQuery): void => {
    if (!open) return;
    try {
      port.postMessage(message);
    } catch (err) {
      console.warn("[webserial] content port post failed", err);
    }
  };

  port.onMessage.addListener((message) => {
    lastHeard = performance.now();
    if (__WEBSERIAL_DEV__) {
      const m = message as { cid?: unknown; type?: unknown; body?: unknown } | null;
      if (m?.type === "dev.probe" && typeof m.cid === "number" && isProbeSpec(m.body)) {
        const cid = m.cid;
        nativeRateProbe(link, origin, m.body).then(
          (body) => reply({ cid, type: "result", body }),
          (err: unknown) => reply(toWire(cid, err)),
        );
        return;
      }
      if (m?.type === "dev.ballast" && typeof m.cid === "number") {
        // Marks this worker's web process by its footprint, so a test can find and kill it (ADR 0013).
        (globalThis as { __ballast?: Uint8Array }).__ballast = new Uint8Array(400 << 20).fill(1);
        reply({ cid: m.cid, type: "result", body: {} });
        return;
      }
    }
    let req: CallRequest;
    try {
      req = parseCallRequest(message);
    } catch (err) {
      // Content scripts are ours; a malformed call means a compromised or mismatched renderer.
      console.warn("[webserial] malformed call; dropping port", err);
      port.disconnect();
      open = false;
      return;
    }
    if (inFlight >= MAX_CALLS_IN_FLIGHT) {
      reply(toWire(req.cid, new BridgeError("InvalidStateError", "too many calls in flight")));
      return;
    }
    inFlight++;
    if (req.type === "serial.requestPort") requests.add(req.body.request);
    // A content script whose page held ports open across a worker restart declares them again, so they still
    // close when the page goes away. It can only name ports for its own origin, which it could close anyway.
    if (req.type === "ports.held") for (const handle of req.body.ports) opened.add(handle);
    accessError(port.sender, origin)
      .then((denied) => {
        if (denied !== null) throw denied;
        return handle(req, origin, port.sender?.tab?.id);
      })
      .then(
        (body) => {
          if (req.type === "port.open") opened.add(req.body.port);
          else if (req.type === "port.close" || req.type === "port.forget") opened.delete(req.body.port);
          reply({ cid: req.cid, type: "result", body });
        },
        (err: unknown) => reply(toWire(req.cid, err)),
      )
      .finally(() => inFlight--);
  });
});
