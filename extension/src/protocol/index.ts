import { isBase64 } from "./base64";
import {
  type Check,
  SchemaError,
  array,
  boolean,
  integer,
  isPlainObject,
  literal,
  nullable,
  object,
  oneOf,
  oneOfNumbers,
  optional,
  string,
} from "./schema";

export { SchemaError } from "./schema";

// Bump on any wire change; docs/protocol.md is the spec.
export const PROTOCOL_VERSION = 6;

// Largest payload the extension side will put in one message, before base64: half the largest native reply
// Safari was seen to deliver (ADR 0007). The app has its own, smaller ceiling; hello takes the min.
export const EXTENSION_MAX_CHUNK_BYTES = 16 * 1024 * 1024;

// Hard cap on any `data` field, echo included.
export const MAX_DATA_BYTES = EXTENSION_MAX_CHUNK_BYTES;

export const MAX_WAIT_MS = 120_000;

/** Per page channel: bounds memory a page can pin in the content script and the shared background. */
export const MAX_CALLS_IN_FLIGHT = 64;

/** Most filters one requestPort may carry (the app enforces the same). */
export const MAX_FILTERS = 64;

/** Most ports one serial.watch may list as known (the app enforces the same). */
export const MAX_KNOWN_PORTS = 256;

/** runtime.Port name used between content scripts and the background. */
export const CONTENT_PORT_NAME = "webserial";

/** runtime.Port name used between the toolbar popup and the background (ADR 0011). */
export const UI_PORT_NAME = "webserial-ui";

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

/** Non-fatal receive errors: the readable errors, a new one continues after it (spec "readable attribute"). */
export const RECEIVE_ERROR_NAMES = ["BreakError", "FramingError", "ParityError", "BufferOverrunError"] as const;
export type ReceiveErrorName = (typeof RECEIVE_ERROR_NAMES)[number];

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
// 128-bit random ids: streams and requestPort calls are chosen by the polyfill, ports by the app (one per
// grant). The app scopes all of them to the requesting origin.
const hexId = string(/^[0-9a-f]{32}$/, 32);
const streamId = hexId;
const portId = hexId;
const u16 = integer(0, 0xffff);
const flag = boolean();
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

// errorsSeen: index of the last receive error the reader consumed (docs/protocol.md, "Receive errors").
const readRequest = object({ offset, maxBytes: integer(1, MAX_DATA_BYTES), errorsSeen: optional(integer(0, MAX_ID)) });
const readResult = object({
  offset,
  data,
  receiveError: optional(
    object({ name: oneOf(RECEIVE_ERROR_NAMES), message: string(/^[^]*$/, 1000), index: integer(1, MAX_ID) }),
  ),
});

const sharedSchemas = {
  echo: schema(object({ data }), object({ data })),
  "loopback.open": schema(object({ stream: streamId }), object({ credit: byteCount })),
  // read: a read riding on the write (docs/protocol.md, "Write with read"); waitMs then holds the read part.
  "stream.write": schema(
    object({ stream: streamId, offset, data, waitMs, read: optional(readRequest) }),
    object({ offset, credit: byteCount, read: optional(readResult), readError: optional(wireError) }),
  ),
  "stream.read": schema(
    object({ stream: streamId, offset, maxBytes: integer(1, MAX_DATA_BYTES), waitMs, errorsSeen: optional(integer(0, MAX_ID)) }),
    readResult,
  ),
  "stream.close": schema(object({ stream: streamId }), object({})),
};

// Web Serial SerialPortFilter, USB only; the polyfill turns spec violations ({}, product without vendor)
// into TypeErrors before they get here.
const portFilter = object({ usbVendorId: u16, usbProductId: optional(u16) });
// SerialPortInfo: what getInfo() reveals, USB vendor and product id only.
const portInfo = object({ usbVendorId: optional(u16), usbProductId: optional(u16) });
const portEntry = object({ port: portId, info: portInfo });
// Every port granted to the origin, present or not; epoch counts how often its device came back since the app
// started watching (docs/protocol.md, "Events").
const epoch = integer(0, MAX_ID);
const watchedPort = object({ port: portId, info: portInfo, epoch, connected: boolean() });

const pendingChoice = object({ status: literal("pending") });
const grantedChoice = object({ status: literal("granted"), port: portId, info: portInfo });
const requestPortResult: Check<ReturnType<typeof pendingChoice> | ReturnType<typeof grantedChoice>> = (value, path) =>
  isPlainObject(value) && value["status"] === "pending" ? pendingChoice(value, path) : grantedChoice(value, path);

const portSchemas = {
  // Held like a read: answered "pending" after waitMs until the user decides; resends with the same
  // `request` attach to the same chooser.
  "serial.requestPort": schema(
    object({ request: hexId, filters: array(portFilter, MAX_FILTERS), waitMs }),
    requestPortResult,
  ),
  "serial.getPorts": schema(object({}), object({ ports: array(portEntry, 4096) })),
  // Held until the origin's available ports differ from `known`.
  "serial.watch": schema(
    object({ known: array(object({ port: portId, epoch, connected: boolean() }), MAX_KNOWN_PORTS), waitMs }),
    object({ ports: array(watchedPort, 4096) }),
  ),
  "port.forget": schema(object({ port: portId }), object({})),
  "port.open": schema(
    object({
      port: portId,
      stream: streamId,
      baudRate: integer(1, 0xffffffff),
      dataBits: oneOfNumbers([7, 8] as const),
      stopBits: oneOfNumbers([1, 2] as const),
      parity: oneOf(["none", "even", "odd"] as const),
      flowControl: oneOf(["none", "hardware"] as const),
    }),
    object({ credit: byteCount }),
  ),
  "port.close": schema(object({ port: portId }), object({})),
  "port.setSignals": schema(
    object({ port: portId, dataTerminalReady: optional(flag), requestToSend: optional(flag), break: optional(flag) }),
    object({}),
  ),
  "port.getSignals": schema(
    object({ port: portId }),
    object({ dataCarrierDetect: flag, clearToSend: flag, ringIndicator: flag, dataSetReady: flag }),
  ),
  // readable.cancel(): the reply is where the reader continues.
  "port.flushInput": schema(object({ port: portId }), object({ offset, errorsSeen: integer(0, MAX_ID) })),
  // writable.abort(): bytes before `offset` the app has not taken are never sent.
  "port.flushOutput": schema(object({ port: portId, offset }), object({ offset })),
  // writable.close(): held until every byte before `offset` was transmitted.
  "port.drain": schema(object({ port: portId, offset, waitMs }), object({ drained: flag })),
};

const negotiated = object({ maxChunkBytes: integer(1, MAX_DATA_BYTES), maxWaitMs: waitMs });

// Extension UI (the toolbar popup; ADR 0011). Never callable from pages: CALLS does not include them, and the
// background accepts them only on the popup's own port. They carry no page origin on the native leg.
const text = (max: number) => string(/^[^]*$/, max);
const session = hexId;
const chooserDevice = object({ device: hexId, name: text(300), detail: text(300) });
const grantEntry = object({
  port: portId,
  origin,
  name: text(300),
  remembered: flag,
  inUse: flag,
  usbVendorId: optional(u16),
  usbProductId: optional(u16),
});
const uiSchemas = {
  "ui.state": schema(
    object({}),
    object({
      grants: array(grantEntry, 4096),
      insecureOrigins: array(origin, 4096),
      pending: array(origin, 4096),
      problems: array(text(1000), 64),
    }),
  ),
  "ui.revoke": schema(object({ port: portId }), object({})),
  "ui.exception.add": schema(object({ origin }), object({})),
  "ui.exception.remove": schema(object({ origin }), object({})),
  // `origin` names the pending requestPort to show; the reply is the only place a device list ever appears.
  "ui.chooser.open": schema(
    object({ origin }),
    object({
      session,
      origin,
      devices: array(chooserDevice, 256),
      guardMs: integer(0, 60_000),
      ttlMs: integer(1, 600_000),
    }),
  ),
  "ui.chooser.poll": schema(object({ session }), object({ devices: array(chooserDevice, 256) })),
  "ui.chooser.select": schema(object({ session, device: hexId, remember: flag }), object({})),
  "ui.chooser.cancel": schema(object({ session }), object({})),
};

/** Calls made by the polyfill; relayed by the content script and answered by the background. */
export const CALLS = {
  info: schema(object({}), negotiated),
  // The content script's own (it refuses it from the page): ports its page holds open, re-declared to a new
  // background worker so they still close when the page goes away (ADR 0013).
  "ports.held": schema(object({ ports: array(portId, 256) }), object({})),
  ...sharedSchemas,
  ...portSchemas,
};

/** Requests on the native leg (background -> appex -> app). */
export const NATIVE = {
  hello: schema(object({ maxChunkBytes: integer(1, MAX_DATA_BYTES) }), negotiated),
  // The background's own: plain-HTTP origins the user excepted (ADR 0002).
  config: schema(object({}), object({ insecureOrigins: array(origin, 4096) })),
  ...sharedSchemas,
  ...portSchemas,
  ...uiSchemas,
};

/** Calls made by the toolbar popup, answered by the background (`ui.context`) or relayed natively. */
export const UI_CALLS = {
  // The pending requestPort of the popup's tab, if any; tracked by the background from content-script traffic.
  "ui.context": schema(object({ tabId: optional(integer(0, MAX_ID)) }), object({ pendingOrigin: nullable(origin) })),
  ...uiSchemas,
};

export type CallType = keyof typeof CALLS;
export type NativeType = keyof typeof NATIVE;
export type CallBody<T extends CallType> = ReturnType<(typeof CALLS)[T]["request"]>;
export type CallResult<T extends CallType> = ReturnType<(typeof CALLS)[T]["result"]>;
export type NativeBody<T extends NativeType> = ReturnType<(typeof NATIVE)[T]["request"]>;
export type NativeResult<T extends NativeType> = ReturnType<(typeof NATIVE)[T]["result"]>;
export type Negotiated = CallResult<"info">;
export type UiType = keyof typeof UI_CALLS;
export type UiBody<T extends UiType> = ReturnType<(typeof UI_CALLS)[T]["request"]>;
export type UiResult<T extends UiType> = ReturnType<(typeof UI_CALLS)[T]["result"]>;
export type ChooserDevice = ReturnType<typeof chooserDevice>;
export type GrantEntry = ReturnType<typeof grantEntry>;

export const CALL_TYPES = Object.keys(CALLS) as CallType[];
export const NATIVE_TYPES = Object.keys(NATIVE) as NativeType[];
export const UI_TYPES = Object.keys(UI_CALLS) as UiType[];

/**
 * Native requests originated by a page carry its browser-asserted origin; hello, config and the popup's ui.*
 * are the extension's own.
 */
export function nativeTypeNeedsOrigin(type: NativeType): boolean {
  return type !== "hello" && type !== "config" && !type.startsWith("ui.");
}

// Polyfill <-> content <-> background leg.

export type CallRequest = { [T in CallType]: { cid: number; type: T; body: CallBody<T> } }[CallType];

export type CallReply =
  | { cid: number; type: "result"; body: unknown }
  | { cid: number; type: "error"; error: WireError };

/** Background -> content: "are you still there?" Answered with a `ports.held` call (ADR 0013). */
export interface ContentQuery {
  type: "ports.query";
}

export function isContentQuery(value: unknown): value is ContentQuery {
  return isPlainObject(value) && value["type"] === "ports.query" && Object.keys(value).length === 1;
}

/** Validates envelope and body. */
export function parseCallRequest(value: unknown): CallRequest {
  const envelope = object({ cid: id, type: oneOf(CALL_TYPES), body: (v) => v })(value, "call");
  return { ...envelope, body: CALLS[envelope.type].request(envelope.body, "call.body") } as CallRequest;
}

export type UiRequest = { [T in UiType]: { cid: number; type: T; body: UiBody<T> } }[UiType];

/** Validates a popup call's envelope and body. */
export function parseUiRequest(value: unknown): UiRequest {
  const envelope = object({ cid: id, type: oneOf(UI_TYPES), body: (v) => v })(value, "call");
  return { ...envelope, body: UI_CALLS[envelope.type].request(envelope.body, "call.body") } as UiRequest;
}

export function parseUiResult<T extends UiType>(type: T, body: unknown): UiResult<T> {
  return UI_CALLS[type].result(body, "reply.body") as UiResult<T>;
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
export function timeoutFor(type: CallType | NativeType | UiType, body: unknown): number {
  const b = body as { waitMs?: number; data?: string };
  const held =
    type === "stream.read" ||
    type === "stream.write" ||
    type === "serial.requestPort" ||
    type === "serial.watch" ||
    type === "port.drain";
  const wait = held ? (b.waitMs ?? 0) : 0;
  // ~1 ms per 1000 base64 chars: well under the ~3 MB/s observed for 32 MiB echoes (ADR 0007).
  const transfer = typeof b.data === "string" ? Math.floor(b.data.length / 1000) : 0;
  return BASE_TIMEOUT_MS + wait + transfer;
}
