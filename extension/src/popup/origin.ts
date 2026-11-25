import { isPotentiallyTrustworthy } from "../background/origin";
import { parseOrigin } from "../protocol";

/**
 * What the user types for an insecure-site exception ("homeassistant.local:8123", "http://ha.lan:8123/x") as
 * a serialized http origin, or null if it is not a plain-HTTP origin that needs one (https and loopback are
 * already secure contexts). Mirrors Origin.insecureOrigin(fromUserInput:) in the app, which re-checks.
 */
export function insecureOriginFromInput(input: string): string | null {
  let text = input.trim();
  if (text === "") return null;
  if (!text.includes("://")) text = `http://${text}`;
  let url: URL;
  try {
    url = new URL(text);
  } catch {
    return null;
  }
  if (url.protocol !== "http:" || url.username !== "" || url.password !== "" || url.hostname === "") return null;
  let origin: string;
  try {
    origin = parseOrigin(url.origin);
  } catch {
    return null;
  }
  return isPotentiallyTrustworthy(origin) ? null : origin;
}

/** Host of an origin for headlines ("example.com wants to connect…"). */
export function hostOf(origin: string): string {
  return new URL(origin).host;
}

export function isInsecure(origin: string): boolean {
  return !isPotentiallyTrustworthy(origin);
}
