import { isBase64 } from "./base64";
import { type Check, SchemaError, integer, isPlainObject, literal, object, oneOf, string } from "./schema";

export { SchemaError } from "./schema";

// Bump on any wire change; docs/protocol.md is the spec.
export const PROTOCOL_VERSION = 1;

// Largest payload the extension side will put in one message, before base64: half the largest native reply
// Safari was seen to deliver (ADR 0007). The app has its own, smaller ceiling; hello takes the min.
export const EXTENSION_MAX_CHUNK_BYTES = 16 * 1024 * 1024;

// Hard cap on any `data` field, echo included.
export const MAX_DATA_BYTES = EXTENSION_MAX_CHUNK_BYTES;

export const MAX_WAIT_MS = 120_000;

/** Per page channel: bounds memory a page can pin in the content script and the shared background. */
export const MAX_CALLS_IN_FLIGHT = 64;

/** runtime.Port name used between content scripts and the background. */
export const CONTENT_PORT_NAME = "webserial";

export const ERROR_NAMES = [
  // Web Serial DOMException names (https://wicg.github.io/serial/)
  "SecurityError",
  "NotFoundError",
  "InvalidStateError",
  "NetworkError",
  "NotSupportedError",
  "NotAllowedError",
  "AbortError",
  "BufferOverrunError",
  "BreakError",
  "FramingError",
  "ParityError",
  "UnknownError",
  // Bridge-level: a peer sent something the schema rejects, or a request timed out after retries.
  "DataError",
  "TimeoutError",
] as const;
export type ErrorName = (typeof ERROR_NAMES)[number];

export interface WireError {
  name: ErrorName;
  message: string;
}

/** An error that crosses the bridge with a DOMException-compatible name. */
export class BridgeError extends Error {
  constructor(
    readonly errorName: ErrorName,
    message: string,
  ) {
    super(message);
    this.name = errorName;
  }

  toWire(): WireError {
    return { name: this.errorName, message: this.message };
  }
}

const MAX_ID = Number.MAX_SAFE_INTEGER;
const base64Chars = Math.ceil(MAX_DATA_BYTES / 3) * 4;

const id = integer(1, MAX_ID);
const offset = integer(0, MAX_ID);
const byteCount = integer(0, MAX_DATA_BYTES);
const waitMs = integer(0, MAX_WAIT_MS);
const data: Check<string> = (value, path) => {
  if (typeof value !== "string") throw new SchemaError(path, "expected string");
  if (value.length > base64Chars) throw new SchemaError(path, `longer than ${base64Chars}`);
  if (!isBase64(value)) throw new SchemaError(path, "malformed base64");
  return value;
};
// 128-bit random id chosen by the extension; the app scopes it to the requesting origin.
const streamId = string(/^[0-9a-f]{32}$/, 32);
// Serialized web origin as produced by URL.origin for http(s) URLs.
const origin = string(/^https?:\/\/(?:[a-z0-9.-]+|\[[0-9a-f:.]+\])(?::[0-9]{1,5})?$/, 300);
const wireError: Check<WireError> = object({ name: oneOf(ERROR_NAMES), message: string(/^[^]*$/, 1000) });

interface Schema<Req, Res> {
  request: Check<Req>;
  result: Check<Res>;
}
function schema<Req, Res>(request: Check<Req>, result: Check<Res>): Schema<Req, Res> {
  return { request, result };
}

const sharedSchemas = {
  echo: schema(object({ data }), object({ data })),
  "loopback.open": schema(object({ stream: streamId }), object({ credit: byteCount })),
  "stream.write": schema(
    object({ stream: streamId, offset, data, waitMs }),
    object({ offset, credit: byteCount }),
  ),
  "stream.read": schema(
    object({ stream: streamId, offset, maxBytes: integer(1, MAX_DATA_BYTES), waitMs }),
    object({ offset, data }),
  ),
  "stream.close": schema(object({ stream: streamId }), object({})),
};

const negotiated = object({ maxChunkBytes: integer(1, MAX_DATA_BYTES), maxWaitMs: waitMs });

/** Calls made by the polyfill; relayed by the content script and answered by the background. */
export const CALLS = {
  info: schema(object({}), negotiated),
  ...sharedSchemas,
};

/** Requests on the native leg (background -> appex -> app). */
export const NATIVE = {
  hello: schema(object({ maxChunkBytes: integer(1, MAX_DATA_BYTES) }), negotiated),
  ...sharedSchemas,
};

export type CallType = keyof typeof CALLS;
export type NativeType = keyof typeof NATIVE;
export type CallBody<T extends CallType> = ReturnType<(typeof CALLS)[T]["request"]>;
export type CallResult<T extends CallType> = ReturnType<(typeof CALLS)[T]["result"]>;
export type NativeBody<T extends NativeType> = ReturnType<(typeof NATIVE)[T]["request"]>;
export type NativeResult<T extends NativeType> = ReturnType<(typeof NATIVE)[T]["result"]>;
export type Negotiated = CallResult<"info">;

export const CALL_TYPES = Object.keys(CALLS) as CallType[];
export const NATIVE_TYPES = Object.keys(NATIVE) as NativeType[];

/** Native requests originated by a page carry its browser-asserted origin; hello is the background's own. */
export function nativeTypeNeedsOrigin(type: NativeType): boolean {
  return type !== "hello";
}

// Polyfill <-> content <-> background leg.

export type CallRequest = { [T in CallType]: { cid: number; type: T; body: CallBody<T> } }[CallType];

export type CallReply =
  | { cid: number; type: "result"; body: unknown }
  | { cid: number; type: "error"; error: WireError };

/** Validates envelope and body. */
export function parseCallRequest(value: unknown): CallRequest {
  const envelope = object({ cid: id, type: oneOf(CALL_TYPES), body: (v) => v })(value, "call");
  return { ...envelope, body: CALLS[envelope.type].request(envelope.body, "call.body") } as CallRequest;
}

/** Validates the envelope only; the caller checks `body` against the schema of the call it made. */
export function parseCallReply(value: unknown): CallReply {
  if (!isPlainObject(value)) throw new SchemaError("reply", "expected object");
  if (value["type"] === "error") return object({ cid: id, type: literal("error"), error: wireError })(value, "reply");
  return object({ cid: id, type: literal("result"), body: (v) => v })(value, "reply");
}

export function parseCallResult<T extends CallType>(type: T, body: unknown): CallResult<T> {
  return CALLS[type].result(body, "reply.body") as CallResult<T>;
}

// Native leg.

export type NativeRequest<T extends NativeType = NativeType> =
  | { v: typeof PROTOCOL_VERSION; id: number; type: T; body: NativeBody<T> }
  | { v: typeof PROTOCOL_VERSION; id: number; type: T; origin: string; body: NativeBody<T> };

export type NativeReply =
  | { v: typeof PROTOCOL_VERSION; id: number; type: "result"; body: unknown }
  | { v: typeof PROTOCOL_VERSION; id: number; type: "error"; error: WireError };

export function parseNativeRequest(value: unknown): NativeRequest {
  if (!isPlainObject(value)) throw new SchemaError("request", "expected object");
  const type = oneOf(NATIVE_TYPES)(value["type"], "request.type");
  const shape = nativeTypeNeedsOrigin(type)
    ? object({ v: literal(PROTOCOL_VERSION), id, type: literal(type), origin, body: NATIVE[type].request })
    : object({ v: literal(PROTOCOL_VERSION), id, type: literal(type), body: NATIVE[type].request });
  return shape(value, "request") as NativeRequest;
}

export function parseNativeReply(value: unknown): NativeReply {
  if (!isPlainObject(value)) throw new SchemaError("reply", "expected object");
  const v = literal(PROTOCOL_VERSION);
  if (value["type"] === "error") return object({ v, id, type: literal("error"), error: wireError })(value, "reply");
  return object({ v, id, type: literal("result"), body: (b) => b })(value, "reply");
}

export function parseNativeResult<T extends NativeType>(type: T, body: unknown): NativeResult<T> {
  return NATIVE[type].result(body, "reply.body") as NativeResult<T>;
}

export function parseOrigin(value: unknown): string {
  return origin(value, "origin");
}

export const BASE_TIMEOUT_MS = 5000;

/** Per-attempt native timeout: held requests add their hold time, big payloads add transfer time. */
export function timeoutFor(type: CallType | NativeType, body: unknown): number {
  const b = body as { waitMs?: number; data?: string };
  const wait = type === "stream.read" || type === "stream.write" ? (b.waitMs ?? 0) : 0;
  // ~1 ms per 1000 base64 chars: well under the ~3 MB/s observed for 32 MiB echoes (ADR 0007).
  const transfer = typeof b.data === "string" ? Math.floor(b.data.length / 1000) : 0;
  return BASE_TIMEOUT_MS + wait + transfer;
}
