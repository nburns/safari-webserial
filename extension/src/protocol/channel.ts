// Page-world <-> content-script channel setup (docs/protocol.md, "Page channel").

export const HANDSHAKE_TYPE = "webserial.channel";

export interface Handshake {
  type: typeof HANDSHAKE_TYPE;
  /** Per-navigation channel id: fresh for every document the content script runs in. */
  nonce: string;
}

export function isHandshake(data: unknown, ports: readonly MessagePort[]): data is Handshake {
  if (typeof data !== "object" || data === null || ports.length !== 1) return false;
  const d = data as Record<string, unknown>;
  return (
    Object.keys(d).length === 2 &&
    d["type"] === HANDSHAKE_TYPE &&
    typeof d["nonce"] === "string" &&
    /^[0-9a-f]{32}$/.test(d["nonce"])
  );
}
