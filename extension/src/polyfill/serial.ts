// navigator.serial: the Web Serial API (https://wicg.github.io/serial/, now https://serial.spec.whatwg.org/)
// over a pluggable SerialTransport. Interface objects follow WebIDL's ECMAScript binding closely enough for
// idlharness (brand checks, property attributes, function names and lengths, Symbol.toStringTag).
//
// Stream semantics follow the spec's algorithms and, where it leaves room, Chrome's observable behavior (the
// Chromium wpt_internal/serial suite). Google's web-serial-polyfill (Apache-2.0,
// https://github.com/google/web-serial-polyfill) was consulted for how a polyfill drives byte streams; no code
// is taken from it.

import { BridgeError } from "../protocol";
import { Listeners, EventHandlerSlot, dispatch, type PathEntry } from "./events";
import type {
  InputSignals,
  OpenOptions,
  OutputSignals,
  PortConnection,
  PortEvent,
  PortInfoRecord,
  PortRecord,
  SerialTransport,
  UsbFilter,
} from "./transport";
import {
  bluetoothServiceUUID,
  dictionary,
  domException,
  enforceRange,
  enumeration,
  sequence,
  unsignedModular,
} from "./webidl";

/** Chrome's ceiling for bufferSize (16 MiB); the spec lets implementations reject what they cannot support. */
export const MAX_BUFFER_SIZE = 16 * 1024 * 1024;

const RECEIVE_ERRORS = new Set(["BreakError", "FramingError", "ParityError", "BufferOverrunError"]);

type PortState = "closed" | "opening" | "opened" | "closing" | "forgetting" | "forgotten";

interface SerialState {
  owner: Serial;
  transport: SerialTransport;
  ports: Map<string, SerialPort>;
  listeners: Listeners;
  onconnect: EventHandlerSlot;
  ondisconnect: EventHandlerSlot;
  watching: boolean;
  /** Ports whose forget() ran in this document: their late events are not news to the page. */
  forgotten: Set<string>;
  isDetached: () => boolean;
  hasActivation: () => boolean;
}

interface PortSlots {
  serial: Serial;
  id: string;
  info: PortInfoRecord;
  connected: boolean;
  state: PortState;
  bufferSize: number;
  readable: ReadableStream<Uint8Array> | null;
  readFatal: boolean;
  writable: WritableStream<unknown> | null;
  writeFatal: boolean;
  pendingClose: { resolve: () => void } | null;
  conn: PortConnection | null;
  /** Aborts the pull in progress on the current readable. */
  readAbort: AbortController | null;
  listeners: Listeners;
  onconnect: EventHandlerSlot;
  ondisconnect: EventHandlerSlot;
}

const serialSlots = new WeakMap<object, SerialState>();
const portSlots = new WeakMap<object, PortSlots>();
let constructing = false;

function illegal(): TypeError {
  return new TypeError("Illegal invocation");
}

function serialState(self: unknown): SerialState {
  const state = serialSlots.get(self as object);
  if (state === undefined) throw illegal();
  return state;
}

function portState(self: unknown): PortSlots {
  const state = portSlots.get(self as object);
  if (state === undefined) throw illegal();
  return state;
}

/** Runs a promise-returning operation the way a WebIDL binding does: synchronous throws become rejections. */
function promiseOp<T>(body: () => Promise<T> | T): Promise<T> {
  try {
    return Promise.resolve(body());
  } catch (err) {
    return Promise.reject(err);
  }
}

/** Turns a transport failure into what the page sees. */
function toDOM(err: unknown): unknown {
  if (err instanceof BridgeError) {
    // Bridge-level failures (a malformed message, a lost reply) are not Web Serial errors.
    const name = err.errorName === "DataError" || err.errorName === "TimeoutError" ? "NetworkError" : err.errorName;
    return domException(name, err.message);
  }
  return err;
}

function nameOf(err: unknown): string | undefined {
  if (err instanceof BridgeError) return err.errorName;
  if (err instanceof DOMException) return err.name;
  return undefined;
}

function infoCopy(info: PortInfoRecord): PortInfoRecord {
  const out: PortInfoRecord = {};
  if (info.usbVendorId !== undefined) out.usbVendorId = info.usbVendorId;
  if (info.usbProductId !== undefined) out.usbProductId = info.usbProductId;
  return out;
}

export class Serial extends EventTarget {
  constructor(...args: never[]) {
    if (!constructing) throw new TypeError("Illegal constructor");
    super();
    void args;
  }

  get onconnect(): unknown {
    return serialState(this).onconnect.get();
  }
  set onconnect(value: unknown) {
    const state = serialState(this);
    state.onconnect.set(value);
    startWatching(state);
  }

  get ondisconnect(): unknown {
    return serialState(this).ondisconnect.get();
  }
  set ondisconnect(value: unknown) {
    const state = serialState(this);
    state.ondisconnect.set(value);
    startWatching(state);
  }

  getPorts(): Promise<SerialPort[]> {
    return promiseOp(async () => {
      const state = serialState(this);
      if (state.isDetached()) throw domException("NotSupportedError", "The document is detached.");
      startWatching(state);
      let records: PortRecord[];
      try {
        records = await state.transport.getPorts();
      } catch (err) {
        throw toDOM(err);
      }
      return records.map((record) => portFor(this, state, record));
    });
  }

  requestPort(options?: unknown): Promise<SerialPort> {
    return promiseOp(async () => {
      const state = serialState(this);
      const filters = requestOptions(options);
      if (state.isDetached()) throw domException("NotSupportedError", "The document is detached.");
      if (!state.hasActivation()) {
        throw domException("SecurityError", "Must be handling a user gesture to show a permission request.");
      }
      startWatching(state);
      if (filters.bluetoothOnly) {
        // No port here is a Bluetooth service, so the chooser would be empty (ADR 0012).
        throw domException("NotFoundError", "No port selected by the user.");
      }
      let record: PortRecord;
      try {
        record = await state.transport.requestPort(filters.usb);
      } catch (err) {
        throw toDOM(err);
      }
      state.forgotten.delete(record.id);
      return portFor(this, state, record);
    });
  }

  override addEventListener(type: unknown, callback: unknown, options?: unknown): void {
    const state = serialState(this);
    if (state.isDetached()) return;
    state.listeners.add(type, callback, options);
    if (type === "connect" || type === "disconnect") startWatching(state);
  }

  override removeEventListener(type: unknown, callback: unknown, options?: unknown): void {
    serialState(this).listeners.remove(type, callback, options);
  }

  override dispatchEvent(event: unknown): boolean {
    return dispatch(event, [{ target: this, listeners: serialState(this).listeners }]);
  }
}

interface ParsedRequest {
  usb: UsbFilter[];
  /** Filters were given and every one of them names a Bluetooth service. */
  bluetoothOnly: boolean;
}

/** SerialPortRequestOptions conversion and the spec's filter checks. */
function requestOptions(options: unknown): ParsedRequest {
  const dict = dictionary(options, "SerialPortRequestOptions");
  const allowed = dict["allowedBluetoothServiceClassIds"];
  if (allowed !== undefined) {
    for (const uuid of sequence(allowed, "allowedBluetoothServiceClassIds")) {
      bluetoothServiceUUID(uuid, "allowedBluetoothServiceClassIds");
    }
  }
  const rawFilters = dict["filters"];
  if (rawFilters === undefined) return { usb: [], bluetoothOnly: false };
  const usb: UsbFilter[] = [];
  let bluetooth = 0;
  const list = sequence(rawFilters, "filters");
  for (const raw of list) {
    const f = dictionary(raw, "SerialPortFilter");
    // Members in lexicographic order, as WebIDL dictionary conversion reads them.
    const bt = f["bluetoothServiceClassId"];
    const serviceClass = bt === undefined ? undefined : bluetoothServiceUUID(bt, "bluetoothServiceClassId");
    const productRaw = f["usbProductId"];
    const product = productRaw === undefined ? undefined : unsignedModular(productRaw, 16);
    const vendorRaw = f["usbVendorId"];
    const vendor = vendorRaw === undefined ? undefined : unsignedModular(vendorRaw, 16);
    if (serviceClass !== undefined) {
      if (vendor !== undefined || product !== undefined) {
        throw new TypeError("A filter cannot specify both a Bluetooth service class ID and USB IDs.");
      }
      bluetooth++;
      continue;
    }
    if (vendor === undefined) {
      throw new TypeError(
        product === undefined
          ? "A filter cannot be empty."
          : "A filter containing a usbProductId must also contain a usbVendorId.",
      );
    }
    usb.push(product === undefined ? { usbVendorId: vendor } : { usbVendorId: vendor, usbProductId: product });
  }
  return { usb, bluetoothOnly: list.length > 0 && bluetooth === list.length };
}

function portFor(serial: Serial, state: SerialState, record: PortRecord): SerialPort {
  let port = state.ports.get(record.id);
  if (port === undefined) {
    constructing = true;
    try {
      port = new SerialPort();
    } finally {
      constructing = false;
    }
    const listeners = new Listeners();
    portSlots.set(port, {
      serial,
      id: record.id,
      info: infoCopy(record.info),
      connected: record.connected,
      state: "closed",
      bufferSize: 255,
      readable: null,
      readFatal: false,
      writable: null,
      writeFatal: false,
      pendingClose: null,
      conn: null,
      readAbort: null,
      listeners,
      onconnect: new EventHandlerSlot("connect", listeners),
      ondisconnect: new EventHandlerSlot("disconnect", listeners),
    });
    state.ports.set(record.id, port);
  } else {
    portState(port).connected = record.connected;
  }
  return port;
}

/** Port events start flowing once the page shows interest: a port query or a connect/disconnect listener. */
function startWatching(state: SerialState): void {
  if (state.watching || state.isDetached()) return;
  state.watching = true;
  state.transport.watch((event) => onPortEvent(state.owner, state, event));
}

function onPortEvent(serial: Serial, state: SerialState, event: PortEvent): void {
  if (state.forgotten.has(event.port.id)) return;
  const port = portFor(serial, state, event.port);
  const slots = portState(port);
  slots.connected = event.type === "connect";
  port.dispatchEvent(new Event(event.type, { bubbles: true }));
}

export class SerialPort extends EventTarget {
  constructor(...args: never[]) {
    if (!constructing) throw new TypeError("Illegal constructor");
    super();
    void args;
  }

  get onconnect(): unknown {
    return portState(this).onconnect.get();
  }
  set onconnect(value: unknown) {
    const slots = portState(this);
    slots.onconnect.set(value);
    startWatching(serialState(slots.serial));
  }

  get ondisconnect(): unknown {
    return portState(this).ondisconnect.get();
  }
  set ondisconnect(value: unknown) {
    const slots = portState(this);
    slots.ondisconnect.set(value);
    startWatching(serialState(slots.serial));
  }

  get connected(): boolean {
    return portState(this).connected;
  }

  get readable(): ReadableStream<Uint8Array> | null {
    const slots = portState(this);
    if (slots.readable !== null) return slots.readable;
    if (slots.state !== "opened" || slots.readFatal || slots.conn === null) return null;
    slots.readable = createReadable(slots, slots.conn);
    return slots.readable;
  }

  get writable(): WritableStream<unknown> | null {
    const slots = portState(this);
    if (slots.writable !== null) return slots.writable;
    if (slots.state !== "opened" || slots.writeFatal || slots.conn === null) return null;
    slots.writable = createWritable(slots, slots.conn);
    return slots.writable;
  }

  getInfo(): PortInfoRecord {
    return infoCopy(portState(this).info);
  }

  open(options: unknown): Promise<void> {
    return promiseOp(async () => {
      const slots = portState(this);
      const opts = openOptions(options);
      const serial = serialState(slots.serial);
      if (serial.isDetached()) throw domException("NotSupportedError", "The document is detached.");
      // Chrome: a forgotten port fails like any port the OS will not open.
      if (slots.state === "forgotten") throw domException("NetworkError", "Failed to open serial port.");
      if (slots.state !== "closed") throw domException("InvalidStateError", "The port is already open.");
      slots.state = "opening";
      let conn: PortConnection;
      try {
        conn = await serial.transport.open(slots.id, opts);
      } catch (err) {
        if (slots.state === "opening") slots.state = "closed";
        // Spec: any failure to open is a NetworkError.
        throw domException("NetworkError", err instanceof Error ? err.message : "Failed to open serial port.");
      }
      if (slots.state !== "opening") {
        // Forgotten while opening.
        void conn.close().catch(() => undefined);
        throw domException("NetworkError", "Failed to open serial port.");
      }
      slots.conn = conn;
      slots.bufferSize = opts.bufferSize;
      slots.readFatal = false;
      slots.writeFatal = false;
      slots.state = "opened";
    });
  }

  setSignals(signals?: unknown): Promise<void> {
    return promiseOp(async () => {
      const slots = portState(this);
      const out = outputSignals(signals);
      if (slots.state !== "opened" || slots.conn === null) {
        throw domException("InvalidStateError", "The port is closed.");
      }
      if (out.dataTerminalReady === undefined && out.requestToSend === undefined && out.break === undefined) {
        throw new TypeError("Signals dictionary is empty.");
      }
      try {
        await slots.conn.setSignals(out);
      } catch (err) {
        throw signalFailure(err, "Failed to set control signals.");
      }
    });
  }

  getSignals(): Promise<InputSignals> {
    return promiseOp(async () => {
      const slots = portState(this);
      if (slots.state !== "opened" || slots.conn === null) {
        throw domException("InvalidStateError", "The port is closed.");
      }
      let signals: InputSignals;
      try {
        signals = await slots.conn.getSignals();
      } catch (err) {
        throw signalFailure(err, "Failed to get control signals.");
      }
      return {
        dataCarrierDetect: signals.dataCarrierDetect,
        clearToSend: signals.clearToSend,
        ringIndicator: signals.ringIndicator,
        dataSetReady: signals.dataSetReady,
      };
    });
  }

  close(): Promise<void> {
    return promiseOp(() => {
      const slots = portState(this);
      if (slots.state !== "opened") throw domException("InvalidStateError", "The port is already closed.");
      // Chrome checks the locks before anything changes, so a refused close leaves the port open.
      if (slots.readable?.locked === true || slots.writable?.locked === true) {
        throw new TypeError("Cannot cancel a locked stream");
      }
      const cancelled = slots.readable !== null ? slots.readable.cancel() : Promise.resolve();
      const aborted =
        slots.writable !== null
          ? slots.writable.abort(domException("InvalidStateError", "The port is closing."))
          : Promise.resolve();
      const pendingClose = new Promise<void>((resolve) => {
        slots.pendingClose = { resolve };
      });
      if (slots.readable === null && slots.writable === null) slots.pendingClose?.resolve();
      slots.state = "closing";
      return Promise.all([cancelled, aborted, pendingClose]).then(
        async () => {
          const conn = slots.conn;
          slots.conn = null;
          try {
            await conn?.close();
          } catch (err) {
            // The spec gives close() no failure after this point; the app closes idle ports by itself.
            console.warn("[webserial] closing the port failed", err);
          }
          slots.pendingClose = null;
          slots.readFatal = false;
          slots.writeFatal = false;
          if (slots.state === "closing") slots.state = "closed";
        },
        (reason: unknown) => {
          slots.pendingClose = null;
          throw reason;
        },
      );
    });
  }

  forget(): Promise<void> {
    return promiseOp(async () => {
      const slots = portState(this);
      const serial = serialState(slots.serial);
      if (serial.isDetached()) throw domException("NotSupportedError", "The document is detached.");
      slots.state = "forgetting";
      serial.forgotten.add(slots.id);
      try {
        await serial.transport.forget(slots.id);
      } catch (err) {
        throw toDOM(err);
      } finally {
        serial.ports.delete(slots.id);
        // Spec: becoming "forgotten" may be treated as a disconnect by the streams.
        const lost = domException("NetworkError", "The device has been lost.");
        slots.readAbort?.abort();
        slots.readFatal = true;
        slots.writeFatal = true;
        errorReadable(slots, lost);
        errorWritable(slots, lost);
        const conn = slots.conn;
        slots.conn = null;
        if (conn !== null) void conn.close().catch(() => undefined);
        slots.state = "forgotten";
      }
    });
  }

  override addEventListener(type: unknown, callback: unknown, options?: unknown): void {
    const slots = portState(this);
    if (serialState(slots.serial).isDetached()) return;
    slots.listeners.add(type, callback, options);
    if (type === "connect" || type === "disconnect") startWatching(serialState(slots.serial));
  }

  override removeEventListener(type: unknown, callback: unknown, options?: unknown): void {
    portState(this).listeners.remove(type, callback, options);
  }

  override dispatchEvent(event: unknown): boolean {
    const slots = portState(this);
    const path: PathEntry[] = [
      { target: this, listeners: slots.listeners },
      { target: slots.serial, listeners: serialState(slots.serial).listeners },
    ];
    return dispatch(event, path);
  }
}

function signalFailure(err: unknown, message: string): unknown {
  // A revoked or closed port is InvalidStateError; an OS failure is NetworkError (spec).
  const name = nameOf(err);
  if (name === "InvalidStateError") return toDOM(err);
  return domException("NetworkError", err instanceof Error && err.message !== "" ? err.message : message);
}

/** SerialOptions conversion (members in lexicographic order) and the spec's open() checks. */
function openOptions(options: unknown): OpenOptions {
  const dict = dictionary(options, "SerialOptions");
  const baudRaw = dict["baudRate"];
  if (baudRaw === undefined) throw new TypeError("Failed to read the 'baudRate' property: Required member is undefined.");
  const baudRate = enforceRange(baudRaw, 0xffffffff, "baudRate");
  const bufferRaw = dict["bufferSize"];
  const bufferSize = bufferRaw === undefined ? 255 : enforceRange(bufferRaw, 0xffffffff, "bufferSize");
  const dataRaw = dict["dataBits"];
  const dataBits = dataRaw === undefined ? 8 : enforceRange(dataRaw, 0xff, "dataBits");
  const flowRaw = dict["flowControl"];
  const flowControl = flowRaw === undefined ? "none" : enumeration(flowRaw, ["none", "hardware"] as const, "FlowControlType");
  const parityRaw = dict["parity"];
  const parity = parityRaw === undefined ? "none" : enumeration(parityRaw, ["none", "even", "odd"] as const, "ParityType");
  const stopRaw = dict["stopBits"];
  const stopBits = stopRaw === undefined ? 1 : enforceRange(stopRaw, 0xff, "stopBits");
  if (baudRate === 0) throw new TypeError("Requested baud rate must be greater than zero.");
  if (dataBits !== 7 && dataBits !== 8) throw new TypeError("Requested number of data bits must be 7 or 8.");
  if (stopBits !== 1 && stopBits !== 2) throw new TypeError("Requested number of stop bits must be 1 or 2.");
  if (bufferSize === 0) throw new TypeError("Requested buffer size must be greater than zero.");
  if (bufferSize > MAX_BUFFER_SIZE) {
    throw new TypeError(`Requested buffer size (${bufferSize} bytes) is greater than the maximum allowed (${MAX_BUFFER_SIZE} bytes).`);
  }
  return { baudRate, dataBits, stopBits, parity, bufferSize, flowControl };
}

function outputSignals(signals: unknown): OutputSignals {
  const dict = dictionary(signals, "SerialOutputSignals");
  const out: OutputSignals = {};
  // Lexicographic member order: break, dataTerminalReady, requestToSend.
  const brk = dict["break"];
  if (brk !== undefined) out.break = Boolean(brk);
  const dtr = dict["dataTerminalReady"];
  if (dtr !== undefined) out.dataTerminalReady = Boolean(dtr);
  const rts = dict["requestToSend"];
  if (rts !== undefined) out.requestToSend = Boolean(rts);
  return out;
}

// Streams (spec "readable attribute" and "writable attribute").

function handleClosingReadable(slots: PortSlots, stream: ReadableStream<Uint8Array>): void {
  if (slots.readable !== stream) return;
  slots.readable = null;
  slots.readAbort = null;
  if (slots.writable === null) slots.pendingClose?.resolve();
}

function handleClosingWritable(slots: PortSlots, stream: WritableStream<unknown>): void {
  if (slots.writable !== stream) return;
  slots.writable = null;
  if (slots.readable === null) slots.pendingClose?.resolve();
}

const readableControllers = new WeakMap<ReadableStream<Uint8Array>, ReadableByteStreamController>();
const writableControllers = new WeakMap<WritableStream<unknown>, WritableStreamDefaultController>();

function errorReadable(slots: PortSlots, error: unknown): void {
  const stream = slots.readable;
  if (stream === null) return;
  try {
    readableControllers.get(stream)?.error(error);
  } catch {
    // Already closed or errored.
  }
  handleClosingReadable(slots, stream);
}

function errorWritable(slots: PortSlots, error: unknown): void {
  const stream = slots.writable;
  if (stream === null) return;
  writableControllers.get(stream)?.error(error);
  handleClosingWritable(slots, stream);
}

function createReadable(slots: PortSlots, conn: PortConnection): ReadableStream<Uint8Array> {
  const abort = new AbortController();
  slots.readAbort = abort;
  // The source's callbacks run after construction, except start(), which only stashes the controller.
  const self: { controller: ReadableByteStreamController | null } = { controller: null };
  const source = {
    type: "bytes" as const,
    start(controller: ReadableByteStreamController): void {
      self.controller = controller;
    },
    async pull(controller: ReadableByteStreamController): Promise<void> {
      const view = controller.byobRequest?.view ?? null;
      const want = view !== null ? view.byteLength : Math.max(1, controller.desiredSize ?? 1);
      let bytes: Uint8Array;
      try {
        bytes = await conn.read(want, abort.signal);
      } catch (err) {
        if (abort.signal.aborted || slots.readable !== stream) return;
        const name = nameOf(err);
        if (name === "NetworkError") slots.readFatal = true;
        // Receive errors and OS errors end this stream; the next `readable` continues after them.
        const error = toDOM(err);
        controller.error(error);
        handleClosingReadable(slots, stream);
        if (name !== undefined && !RECEIVE_ERRORS.has(name) && name !== "NetworkError" && name !== "UnknownError") {
          console.warn("[webserial] unexpected read failure", err);
        }
        return;
      }
      if (abort.signal.aborted || slots.readable !== stream) return;
      controller.enqueue(bytes as Uint8Array<ArrayBuffer>);
    },
    async cancel(): Promise<void> {
      abort.abort();
      try {
        await conn.discardInput();
      } catch (err) {
        // The port may already be gone (disconnect, forget); there is nothing left to discard then.
        if (nameOf(err) !== "NetworkError" && nameOf(err) !== "InvalidStateError") throw toDOM(err);
      } finally {
        handleClosingReadable(slots, stream);
      }
    },
  };
  const stream = new ReadableStream(source as UnderlyingByteSource, { highWaterMark: slots.bufferSize }) as ReadableStream<Uint8Array>;
  if (self.controller !== null) readableControllers.set(stream, self.controller);
  return stream;
}

/** A live view of a BufferSource chunk; it reads as empty once the buffer is detached. */
function chunkView(chunk: unknown): { bytes: () => Uint8Array } {
  // A detached buffer has byteLength 0, and wrapping it would throw.
  if (chunk instanceof ArrayBuffer) {
    return { bytes: () => (chunk.byteLength === 0 ? new Uint8Array(0) : new Uint8Array(chunk)) };
  }
  if (ArrayBuffer.isView(chunk)) {
    return {
      bytes: () =>
        chunk.byteLength === 0 ? new Uint8Array(0) : new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength),
    };
  }
  throw new TypeError("The provided value is not of type '(ArrayBuffer or ArrayBufferView)'.");
}

function createWritable(slots: PortSlots, conn: PortConnection): WritableStream<unknown> {
  let controllerSeen: WritableStreamDefaultController | null = null;
  const fail = (err: unknown): unknown => {
    const name = nameOf(err);
    if (name === "NetworkError") slots.writeFatal = true;
    handleClosingWritable(slots, stream);
    return toDOM(err);
  };
  const sink: UnderlyingSink<unknown> = {
    start(controller) {
      controllerSeen = controller;
    },
    async write(chunk, controller) {
      const view = chunkView(chunk);
      const signal = controller.signal;
      // Copied a bufferSize slice at a time, like Chrome's data pipe: the page may detach the buffer meanwhile,
      // which ends the write early and successfully (Chrome's semantics; the spec leaves it open).
      for (let offset = 0; ; offset += slots.bufferSize) {
        const live = view.bytes();
        if (offset >= live.length) break;
        const slice = live.slice(offset, offset + slots.bufferSize);
        try {
          await conn.write(slice, signal);
        } catch (err) {
          if (signal.aborted) throw signal.reason;
          throw fail(err);
        }
        if (signal.aborted) throw signal.reason;
      }
    },
    async close() {
      try {
        await conn.drain();
      } catch (err) {
        throw fail(err);
      }
      handleClosingWritable(slots, stream);
    },
    async abort() {
      try {
        await conn.discardOutput();
      } catch (err) {
        throw fail(err);
      }
      handleClosingWritable(slots, stream);
    },
  };
  const strategy = new ByteLengthQueuingStrategy({ highWaterMark: slots.bufferSize });
  const stream = new WritableStream(sink, strategy as QueuingStrategy<unknown>);
  if (controllerSeen !== null) writableControllers.set(stream, controllerSeen);
  return stream;
}

// Installation.

/** WebIDL attributes and operations are enumerable; class syntax makes them non-enumerable. */
function webidlShape(ctor: { prototype: object; name: string }, members: string[]): void {
  for (const name of members) {
    const desc = Object.getOwnPropertyDescriptor(ctor.prototype, name);
    if (desc !== undefined) Object.defineProperty(ctor.prototype, name, { ...desc, enumerable: true });
  }
  Object.defineProperty(ctor.prototype, Symbol.toStringTag, {
    value: ctor.name,
    writable: false,
    enumerable: false,
    configurable: true,
  });
}

webidlShape(Serial, ["onconnect", "ondisconnect", "getPorts", "requestPort"]);
webidlShape(SerialPort, [
  "onconnect",
  "ondisconnect",
  "connected",
  "readable",
  "writable",
  "getInfo",
  "open",
  "setSignals",
  "getSignals",
  "close",
  "forget",
]);
// Optional arguments do not count toward a WebIDL operation's length.
for (const op of [Serial.prototype.requestPort, SerialPort.prototype.setSignals]) {
  Object.defineProperty(op, "length", { value: 0, configurable: true });
}
for (const ctor of [Serial, SerialPort]) {
  Object.defineProperty(ctor, "length", { value: 0, configurable: true });
  // The overrides that route events through the port -> serial path keep EventTarget's look.
  for (const name of ["addEventListener", "removeEventListener", "dispatchEvent"]) {
    const desc = Object.getOwnPropertyDescriptor(ctor.prototype, name);
    if (desc !== undefined) Object.defineProperty(ctor.prototype, name, { ...desc, enumerable: true });
  }
}

export interface InstallOptions {
  transport: SerialTransport;
  /** Defaults to "the document has no browsing context any more". */
  isDetached?: () => boolean;
  /** Defaults to navigator.userActivation.isActive (missing UserActivation fails closed). */
  hasActivation?: () => boolean;
}

/** Creates the Serial singleton; `install` exposes it, tests use it directly. */
export function createSerial(opts: InstallOptions): Serial {
  constructing = true;
  let serial: Serial;
  try {
    serial = new Serial();
  } finally {
    constructing = false;
  }
  const listeners = new Listeners();
  const state: SerialState = {
    owner: serial,
    transport: opts.transport,
    ports: new Map(),
    listeners,
    onconnect: new EventHandlerSlot("connect", listeners),
    ondisconnect: new EventHandlerSlot("disconnect", listeners),
    watching: false,
    forgotten: new Set(),
    isDetached: opts.isDetached ?? (() => typeof document !== "undefined" && document.defaultView === null),
    hasActivation:
      opts.hasActivation ??
      (() => (navigator as { userActivation?: { isActive: boolean } }).userActivation?.isActive === true),
  };
  serialSlots.set(serial, state);
  return serial;
}

function defineGlobal(name: string, value: unknown): void {
  Object.defineProperty(globalThis, name, { value, writable: true, enumerable: false, configurable: true });
}

/**
 * Exposes navigator.serial, Serial and SerialPort in this window. Replaces an existing definition (the test
 * shim installs over the extension's).
 */
export function install(opts: InstallOptions): Serial {
  const serial = createSerial(opts);
  const navigatorProto = Navigator.prototype;
  const getter = {
    get serial(): Serial {
      if (!(this instanceof Navigator)) throw illegal();
      return serial;
    },
  };
  const desc = Object.getOwnPropertyDescriptor(getter, "serial") as PropertyDescriptor;
  Object.defineProperty(navigatorProto, "serial", { get: desc.get as () => Serial, enumerable: true, configurable: true });
  defineGlobal("Serial", Serial);
  defineGlobal("SerialPort", SerialPort);
  return serial;
}
