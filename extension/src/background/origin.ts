import { BridgeError, parseOrigin } from "../protocol";

/**
 * Origin of the frame behind a content-script port, from browser-asserted sender metadata only.
 * Pages never get to state their own origin.
 */
export function senderOrigin(sender: browser.runtime.MessageSender | undefined, extensionId: string): string {
  if (sender === undefined || sender.id !== extensionId) {
    throw new BridgeError("SecurityError", "port is not from this extension's content script");
  }
  if (typeof sender.url !== "string") throw new BridgeError("SecurityError", "sender has no URL");
  let url: URL;
  try {
    url = new URL(sender.url);
  } catch {
    throw new BridgeError("SecurityError", "sender URL is not parseable");
  }
  // URL.origin is "null" for opaque origins (data:, about:, sandboxed frames are rejected by the content script).
  if (url.protocol !== "https:" && url.protocol !== "http:") {
    throw new BridgeError("SecurityError", `unsupported scheme ${url.protocol}`);
  }
  if (typeof sender.origin === "string" && sender.origin !== url.origin) {
    throw new BridgeError("SecurityError", "sender origin and URL disagree");
  }
  try {
    return parseOrigin(url.origin);
  } catch {
    throw new BridgeError("SecurityError", "sender origin is malformed");
  }
}

/**
 * https://w3c.github.io/webappsec-secure-contexts/#is-origin-trustworthy, restricted to http(s).
 * The content script also checks the frame's isSecureContext, which accounts for ancestors.
 */
export function isPotentiallyTrustworthy(origin: string): boolean {
  const url = new URL(origin);
  if (url.protocol === "https:") return true;
  const host = url.hostname;
  if (host === "localhost" || host.endsWith(".localhost")) return true;
  if (host === "[::1]") return true;
  return /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(host);
}

/**
 * Web Serial's permissions policy defaults to 'self', so a cross-origin frame has no access unless its
 * embedder delegates it with allow="serial". The background cannot see that attribute, so cross-origin
 * frames are refused outright (stricter than the spec; ADR 0009). Returns the error to report, or null.
 */
export function crossOriginFrameError(sender: browser.runtime.MessageSender | undefined, origin: string): BridgeError | null {
  if (sender?.frameId === 0) return null;
  const top = sender?.tab?.url;
  let topOrigin: string;
  try {
    topOrigin = new URL(top ?? "").origin;
  } catch {
    return new BridgeError("SecurityError", "cannot determine the top-level origin");
  }
  return topOrigin === origin ? null : new BridgeError("SecurityError", "Web Serial is not available in cross-origin frames");
}
