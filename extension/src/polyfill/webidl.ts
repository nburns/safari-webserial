// The slice of WebIDL value conversion that the Web Serial IDL needs (https://webidl.spec.whatwg.org/#js-type-mapping).
// Conversions throw TypeError the way a native binding would, so a promise-returning operation rejects with it.

export function dictionary(value: unknown, what: string): Record<string, unknown> {
  if (value === undefined || value === null) return {};
  if (typeof value === "object" || typeof value === "function") return value as Record<string, unknown>;
  throw new TypeError(`${what} is not an object.`);
}

function toNumber(value: unknown): number {
  // Number() throws TypeError for symbols and BigInts, as ToNumber does.
  if (typeof value === "bigint") throw new TypeError("Cannot convert a BigInt value to a number");
  return Number(value);
}

/** [EnforceRange] integer types: NaN, infinities and out-of-range values are TypeErrors. */
export function enforceRange(value: unknown, max: number, what: string): number {
  const n = toNumber(value);
  if (!Number.isFinite(n)) throw new TypeError(`${what} is not a finite number.`);
  const i = Math.trunc(n);
  if (i < 0 || i > max) throw new TypeError(`${what} is outside the range [0, ${max}].`);
  return i;
}

/** Plain (modular) unsigned integer conversion, as for `unsigned short` without [EnforceRange]. */
export function unsignedModular(value: unknown, bits: 16 | 32): number {
  const n = toNumber(value);
  if (!Number.isFinite(n) || n === 0) return 0;
  const i = Math.trunc(n);
  const m = 2 ** bits;
  return ((i % m) + m) % m;
}

export function domString(value: unknown): string {
  // Template literals throw TypeError for symbols, as ToString does.
  return `${value as string}`;
}

export function enumeration<T extends string>(value: unknown, allowed: readonly T[], what: string): T {
  const s = domString(value);
  if (!(allowed as readonly string[]).includes(s)) {
    throw new TypeError(`The provided value '${s}' is not a valid enum value of type ${what}.`);
  }
  return s as T;
}

export function sequence(value: unknown, what: string): unknown[] {
  if (typeof value !== "object" || value === null) throw new TypeError(`${what} is not iterable.`);
  const iterator = (value as { [Symbol.iterator]?: unknown })[Symbol.iterator];
  if (typeof iterator !== "function") throw new TypeError(`${what} is not iterable.`);
  return Array.from(value as Iterable<unknown>);
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/**
 * BluetoothServiceUUID, `(DOMString or unsigned long)`, validated as Web Bluetooth's BluetoothUUID.getService()
 * would: a 16/32-bit alias or a lowercase 128-bit UUID. Assigned-number names ("heart_rate") are not resolved
 * (ADR 0012): no port this implementation offers is a Bluetooth service, so they could never match anyway.
 */
export function bluetoothServiceUUID(value: unknown, what: string): string {
  if (typeof value === "number") {
    const alias = unsignedModular(value, 32);
    return `${alias.toString(16).padStart(8, "0")}-0000-1000-8000-00805f9b34fb`;
  }
  const s = domString(value);
  if (!UUID.test(s)) throw new TypeError(`${what}: invalid Bluetooth service UUID '${s}'.`);
  return s;
}

export function domException(name: string, message: string): DOMException {
  return new DOMException(message, name);
}
