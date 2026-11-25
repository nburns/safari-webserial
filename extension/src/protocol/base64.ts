// Standard (RFC 4648 section 4) base64 with padding, matching Foundation's Data(base64Encoded:).

interface Base64Native {
  toBase64?: (this: Uint8Array) => string;
}
interface Base64NativeCtor {
  fromBase64?: (s: string) => Uint8Array;
}

const nativeTo = (Uint8Array.prototype as Base64Native).toBase64;
const nativeFrom = (Uint8Array as Base64NativeCtor).fromBase64;

export function encodeBase64(bytes: Uint8Array): string {
  if (nativeTo) return nativeTo.call(bytes);
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x8000) {
    s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  }
  return btoa(s);
}

/** Linear-time syntax check (a backtracking regex is too slow on multi-megabyte payloads). */
export function isBase64(s: string): boolean {
  if (s.length % 4 !== 0) return false;
  let end = s.length;
  if (end > 0 && s.charCodeAt(end - 1) === 61) end--;
  if (end > 0 && s.charCodeAt(end - 1) === 61) end--;
  if (s.length - end === 2 && s.charCodeAt(s.length - 3) === 61) return false;
  for (let i = 0; i < end; i++) {
    const c = s.charCodeAt(i);
    const ok =
      (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 43 || c === 47;
    if (!ok) return false;
  }
  return true;
}

export function decodeBase64(s: string): Uint8Array {
  if (!isBase64(s)) throw new TypeError("invalid base64");
  if (nativeFrom) return nativeFrom(s);
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function base64Length(byteCount: number): number {
  return Math.ceil(byteCount / 3) * 4;
}
