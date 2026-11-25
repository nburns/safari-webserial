import { BridgeError, CONTENT_PORT_NAME, MAX_CALLS_IN_FLIGHT, type CallRequest, type CallReply, type NativeBody, parseCallRequest } from "../protocol";
import { InsecureExceptions } from "./exceptions";
import { NativeLink } from "./native";
import { crossOriginFrameError, senderOrigin } from "./origin";
import { TokenBucket } from "./rate";

const NATIVE_APP_ID = "io.burns.WebSerial";

// ~10 messages/s sustained with headroom for short bursts, well under the ~150-in-a-few-seconds cap (ADR 0006).
const bucket = new TokenBucket(30, 10);
const link = new NativeLink({ connect: () => browser.runtime.connectNative(NATIVE_APP_ID), bucket });
const exceptions = new InsecureExceptions(() => link.request("config", {}, null));

async function handle(req: CallRequest, origin: string): Promise<unknown> {
  if (req.type === "info") return link.negotiated();
  // Every call other than info maps 1:1 onto the native request of the same name and body.
  return link.request(req.type, req.body as NativeBody<typeof req.type>, origin);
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

browser.runtime.onConnect.addListener((port) => {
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
  port.onDisconnect.addListener(() => {
    open = false;
  });
  const reply = (message: CallReply): void => {
    if (!open) return;
    try {
      port.postMessage(message);
    } catch (err) {
      console.warn("[webserial] content port post failed", err);
    }
  };

  port.onMessage.addListener((message) => {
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
    accessError(port.sender, origin)
      .then((denied) => {
        if (denied !== null) throw denied;
        return handle(req, origin);
      })
      .then(
        (body) => reply({ cid: req.cid, type: "result", body }),
        (err: unknown) => reply(toWire(req.cid, err)),
      )
      .finally(() => inFlight--);
  });
});
