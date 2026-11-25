// In-page fake serial service: a SerialTransport for the polyfill core plus the automation API that the
// Chromium serial tests drive (WPT resources/chromium/fake-serial.js: addPort, setSelectedPort,
// getFakePort, FakeSerialPort.write/read/simulate*...). It models Chrome's data pipes: each direction is a
// byte pipe of `bufferSize` capacity created when the page starts reading or writing, so backpressure,
// discards and errors behave as the tests expect. Test-only; never part of the shipped extension.

import { BridgeError, type ErrorName } from "../protocol";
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
} from "../polyfill/transport";

/** Mojo replies arrive as tasks; the fake answers on later tasks too, so orderings match Chrome's. */
function nextTask(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 0));
}

function abortError(signal: AbortSignal): BridgeError {
  void signal;
  return new BridgeError("AbortError", "The operation was aborted.");
}

/** A bounded byte pipe with one producer and one consumer. */
class Pipe {
  private chunks: Uint8Array[] = [];
  private size = 0;
  /** Set once the producer will add nothing more; `error` (if any) follows the buffered bytes. */
  ended = false;
  error: BridgeError | null = null;
  /** The pipe was torn down: buffered bytes are gone and both ends fail. */
  broken = false;
  private readonly changed = new Set<() => void>();

  constructor(readonly capacity: number) {}

  get length(): number {
    return this.size;
  }

  private notify(): void {
    for (const wake of [...this.changed]) wake();
  }

  /** Resolves on the next change (or immediately if `signal` aborts). */
  waitForChange(signal?: AbortSignal): Promise<void> {
    return new Promise((resolve) => {
      const done = (): void => {
        this.changed.delete(done);
        signal?.removeEventListener("abort", done);
        resolve();
      };
      this.changed.add(done);
      signal?.addEventListener("abort", done, { once: true });
    });
  }

  /** Writes every byte, waiting for room. Rejects InvalidStateError if the pipe breaks first. */
  async write(bytes: Uint8Array, signal?: AbortSignal): Promise<void> {
    let offset = 0;
    while (offset < bytes.length) {
      if (signal?.aborted) throw abortError(signal);
      if (this.broken || this.ended) throw new BridgeError("InvalidStateError", "The pipe is closed.");
      const room = this.capacity - this.size;
      if (room > 0) {
        const take = Math.min(room, bytes.length - offset);
        this.chunks.push(bytes.slice(offset, offset + take));
        this.size += take;
        offset += take;
        this.notify();
        continue;
      }
      await this.waitForChange(signal);
    }
  }

  /** Takes up to `max` buffered bytes without waiting; empty if none. */
  take(max: number): Uint8Array {
    const n = Math.min(max, this.size);
    const out = new Uint8Array(n);
    let filled = 0;
    while (filled < n) {
      const first = this.chunks[0] as Uint8Array;
      const part = Math.min(first.length, n - filled);
      out.set(first.subarray(0, part), filled);
      filled += part;
      if (part === first.length) this.chunks.shift();
      else this.chunks[0] = first.subarray(part);
    }
    this.size -= n;
    if (n > 0) this.notify();
    return out;
  }

  end(error: BridgeError | null): void {
    this.ended = true;
    this.error = error;
    this.notify();
  }

  break(): void {
    this.broken = true;
    this.chunks = [];
    this.size = 0;
    this.notify();
  }
}

/** Reads from a pipe until `targetLength` bytes or its end. */
async function readWithLength(read: () => Promise<{ value?: Uint8Array; done: boolean }>, targetLength: number): Promise<Uint8Array> {
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { value, done } = await read();
    if (value !== undefined) {
      chunks.push(value);
      total += value.length;
    }
    if (total >= targetLength || done) break;
  }
  const out = new Uint8Array(total);
  let at = 0;
  for (const c of chunks) {
    out.set(c, at);
    at += c.length;
  }
  return out;
}

/** The device end of one fake port, driven by tests (Chrome's FakeSerialPort API). */
export class FakeSerialPort {
  private inputSignals: InputSignals = { dataCarrierDetect: false, clearToSend: false, ringIndicator: false, dataSetReady: false };
  private inputSignalFailure = false;
  private readonly output = { dataTerminalReady: false, requestToSend: false, break: false };
  private outputSignalFailure = false;
  options: OpenOptions | null = null;
  isOpen = false;
  /** Device -> page bytes; exists while the page reads. */
  rx: Pipe | null = null;
  /** Page -> device bytes; exists while the page writes. */
  tx: Pipe | null = null;
  /** A send error reported by the device, not yet delivered to a page operation. */
  sendError: BridgeError | null = null;
  private sendErrorReady = false;
  readonly sendErrorListeners = new Set<() => void>();
  private readonly waiters = new Set<() => void>();

  private notify(): void {
    for (const wake of [...this.waiters]) wake();
  }

  private until(condition: () => boolean): Promise<void> {
    if (condition()) return Promise.resolve();
    return new Promise((resolve) => {
      const check = (): void => {
        if (!condition()) return;
        this.waiters.delete(check);
        resolve();
      };
      this.waiters.add(check);
    });
  }

  // Page side (called through FakeConnection).

  openPort(options: OpenOptions): void {
    this.options = options;
    this.isOpen = true;
    this.sendError = null;
    this.sendErrorReady = false;
    // OS typically sets DTR on open.
    this.output.dataTerminalReady = true;
    this.tx = new Pipe(options.bufferSize);
    this.notify();
  }

  ensureRx(): Pipe {
    if (this.rx === null) {
      this.rx = new Pipe((this.options as OpenOptions).bufferSize);
      this.notify();
    }
    return this.rx;
  }

  ensureTx(): Pipe {
    if (this.tx === null) {
      this.tx = new Pipe((this.options as OpenOptions).bufferSize);
      this.notify();
    }
    return this.tx;
  }

  /** The send error, once the (asynchronous) report of it has arrived. */
  takeSendError(): BridgeError | null {
    if (!this.sendErrorReady || this.sendError === null) return null;
    const error = this.sendError;
    // A disconnect stays: every later operation fails the same way.
    if (error.errorName !== "NetworkError") {
      this.sendError = null;
      this.sendErrorReady = false;
    }
    return error;
  }

  closePort(): void {
    // OS typically clears DTR on close.
    this.output.dataTerminalReady = false;
    this.isOpen = false;
    this.rx?.break();
    this.rx = null;
    this.tx?.break();
    this.tx = null;
    this.notify();
  }

  getSignalsForPage(): InputSignals {
    if (this.inputSignalFailure) throw new BridgeError("NetworkError", "Failed to get control signals.");
    return { ...this.inputSignals };
  }

  setSignalsFromPage(signals: OutputSignals): void {
    if (this.outputSignalFailure) throw new BridgeError("NetworkError", "Failed to set control signals.");
    if (signals.dataTerminalReady !== undefined) this.output.dataTerminalReady = signals.dataTerminalReady;
    if (signals.requestToSend !== undefined) this.output.requestToSend = signals.requestToSend;
    if (signals.break !== undefined) this.output.break = signals.break;
  }

  // Device side (the test API).

  /** Sends bytes to the page; resolves once they all fit in the receive pipe. */
  write(data: Uint8Array): Promise<void> {
    if (this.rx === null) return Promise.reject(new DOMException("The pipe is closed.", "InvalidStateError"));
    return this.rx.write(data).catch((err: unknown) => {
      throw err instanceof BridgeError ? new DOMException(err.message, err.errorName) : err;
    });
  }

  /** Reads what the page wrote, at most 64 bytes per chunk like Chrome's fake. */
  async read(): Promise<{ value?: Uint8Array; done: boolean }> {
    // Chrome's fake reads its data pipe from a watcher task, so page-side continuations run first.
    await nextTask();
    for (;;) {
      const tx = this.tx;
      if (tx === null || tx.broken) return { done: true };
      if (tx.length > 0) return { value: tx.take(64), done: false };
      await tx.waitForChange();
    }
  }

  readWithLength(targetLength: number): Promise<Uint8Array> {
    return readWithLength(() => this.read(), targetLength);
  }

  /** Resolves once the page reads (Chrome: the receive pipe exists). */
  writable(): Promise<void> {
    return this.until(() => this.rx !== null);
  }

  /** Resolves once the page writes (Chrome: the transmit pipe exists). */
  readable(): Promise<void> {
    return this.until(() => this.tx !== null);
  }

  simulateReadError(name: ErrorName): void {
    const rx = this.rx;
    if (rx === null) return;
    // Bytes already sent stay readable; the error comes after them, then the pipe is gone.
    rx.end(new BridgeError(name, name === "NetworkError" ? "The device has been lost." : `${name} received.`));
  }

  simulateParityError(): void {
    this.simulateReadError("ParityError");
  }

  simulateDisconnectOnRead(): void {
    this.simulateReadError("NetworkError");
  }

  simulateWriteError(name: ErrorName): void {
    // The device stops reading at once. The report is already queued when the test's next statement runs (in
    // Chrome it is a mojo message sent now), so it reaches the page before any later task.
    this.tx?.break();
    this.tx = null;
    this.sendError = new BridgeError(name, name === "NetworkError" ? "The device has been lost." : "An unknown system error has occurred.");
    this.sendErrorReady = false;
    queueMicrotask(() => {
      this.sendErrorReady = true;
      for (const listener of [...this.sendErrorListeners]) listener();
    });
  }

  simulateSystemErrorOnWrite(): void {
    this.simulateWriteError("UnknownError");
  }

  simulateDisconnectOnWrite(): void {
    this.simulateWriteError("NetworkError");
  }

  simulateInputSignals(signals: InputSignals): void {
    this.inputSignals = { ...signals };
  }

  simulateInputSignalFailure(fail: boolean): void {
    this.inputSignalFailure = fail;
  }

  get outputSignals(): { dataTerminalReady: boolean; requestToSend: boolean; break: boolean } {
    return { ...this.output };
  }

  simulateOutputSignalFailure(fail: boolean): void {
    this.outputSignalFailure = fail;
  }
}

/** The page's handle on an open FakeSerialPort. */
class FakeConnection implements PortConnection {
  private closed = false;
  /** Page-side operations waiting on the transmit pipe, failed by a send error. */
  private readonly sendOps = new Set<(err: BridgeError) => void>();
  private readonly onSendError = (): void => {
    const error = this.device.takeSendError();
    if (error === null) return;
    const ops = [...this.sendOps];
    this.sendOps.clear();
    // A disconnect fails every later operation too; another error is kept only if nobody is waiting.
    if (ops.length === 0 || error.errorName === "NetworkError") this.pendingSendError = error;
    for (const fail of ops) fail(error);
  };
  private pendingSendError: BridgeError | null = null;

  constructor(private readonly device: FakeSerialPort) {
    device.sendErrorListeners.add(this.onSendError);
  }

  private check(): void {
    if (this.closed || !this.device.isOpen) throw new BridgeError("InvalidStateError", "The port is closed.");
  }

  private takePendingSendError(): BridgeError | null {
    const error = this.pendingSendError;
    if (error !== null && error.errorName !== "NetworkError") this.pendingSendError = null;
    return error;
  }

  /** Runs a transmit-side operation that a send error (arriving now or later) fails. */
  private sendOp<T>(run: () => Promise<T>): Promise<T> {
    const pending = this.takePendingSendError();
    if (pending !== null) return Promise.reject(pending);
    return new Promise<T>((resolve, reject) => {
      const fail = (err: BridgeError): void => reject(err);
      this.sendOps.add(fail);
      run().then(
        (value) => {
          this.sendOps.delete(fail);
          resolve(value);
        },
        (err: unknown) => {
          this.sendOps.delete(fail);
          reject(err);
        },
      );
    });
  }

  async read(maxBytes: number, signal: AbortSignal): Promise<Uint8Array> {
    for (;;) {
      if (signal.aborted) throw abortError(signal);
      this.check();
      const rx = this.device.ensureRx();
      if (rx.length > 0) return rx.take(maxBytes);
      if (rx.broken) {
        this.device.rx = null;
        continue;
      }
      if (rx.ended) {
        const error = rx.error ?? new BridgeError("NetworkError", "The device has been lost.");
        // A disconnect keeps failing; after any other error the next read gets a fresh pipe.
        if (error.errorName !== "NetworkError") this.device.rx = null;
        throw error;
      }
      await rx.waitForChange(signal);
    }
  }

  write(bytes: Uint8Array, signal: AbortSignal): Promise<void> {
    return this.sendOp(async () => {
      this.check();
      for (;;) {
        if (signal.aborted) throw abortError(signal);
        const tx = this.device.tx;
        if (tx !== null) return tx.write(bytes, signal);
        if (this.device.sendError === null) return this.device.ensureTx().write(bytes, signal);
        // The device stopped reading; its error report is on the way and fails this write.
        await new Promise<void>((resolve) => signal.addEventListener("abort", () => resolve(), { once: true }));
      }
    });
  }

  drain(): Promise<void> {
    return this.sendOp(async () => {
      this.check();
      for (;;) {
        const tx = this.device.tx;
        if (tx === null || tx.broken || tx.length === 0) return;
        await tx.waitForChange();
      }
    });
  }

  async discardInput(): Promise<void> {
    this.check();
    await nextTask();
    const rx = this.device.rx;
    this.device.rx = null;
    rx?.break();
  }

  discardOutput(): Promise<void> {
    return this.sendOp(async () => {
      this.check();
      const tx = this.device.tx;
      this.device.tx = null;
      tx?.break();
      await nextTask();
    });
  }

  async setSignals(signals: OutputSignals): Promise<void> {
    this.check();
    await nextTask();
    this.device.setSignalsFromPage(signals);
  }

  async getSignals(): Promise<InputSignals> {
    this.check();
    await nextTask();
    return this.device.getSignalsForPage();
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    this.device.sendErrorListeners.delete(this.onSendError);
    await nextTask();
    this.device.closePort();
  }
}

interface PortEntry {
  token: number;
  info: PortInfoRecord;
  connected: boolean;
  fake: FakeSerialPort;
}

/** The fake service: Chrome's FakeSerialService API, plus the SerialTransport the polyfill core talks to. */
export class FakeSerialService implements SerialTransport {
  private ports = new Map<number, PortEntry>();
  private selected: PortEntry | null = null;
  private nextToken = 0;
  private readonly clients = new Set<(event: PortEvent) => void>();

  // Test API.

  /** Kept for API compatibility: the fake is always bound. */
  start(): void {}
  stop(): void {}

  reset(): void {
    for (const entry of this.ports.values()) if (entry.fake.isOpen) entry.fake.closePort();
    this.ports = new Map();
    this.selected = null;
  }

  addPort(info?: { usbVendorId?: number; usbProductId?: number; connected?: boolean }): number {
    const portInfo: PortInfoRecord = {};
    if (info?.usbVendorId !== undefined) portInfo.usbVendorId = info.usbVendorId;
    if (info?.usbProductId !== undefined) portInfo.usbProductId = info.usbProductId;
    const token = ++this.nextToken;
    const entry: PortEntry = { token, info: portInfo, connected: info?.connected ?? true, fake: new FakeSerialPort() };
    this.ports.set(token, entry);
    if (entry.connected) this.emit("connect", entry);
    return token;
  }

  removePort(token: number): void {
    const entry = this.ports.get(token);
    if (entry === undefined) return;
    this.ports.delete(token);
    entry.connected = false;
    this.emit("disconnect", entry);
  }

  setPortConnectedState(token: number, connected: boolean): void {
    const entry = this.ports.get(token);
    if (entry === undefined || entry.connected === connected) return;
    entry.connected = connected;
    this.emit(connected ? "connect" : "disconnect", entry);
  }

  setSelectedPort(token: number): void {
    this.selected = this.ports.get(token) ?? null;
  }

  getFakePort(token: number): FakeSerialPort | undefined {
    return this.ports.get(token)?.fake;
  }

  private record(entry: PortEntry): PortRecord {
    return { id: `fake-${entry.token}`, info: { ...entry.info }, connected: entry.connected };
  }

  private entry(id: string): PortEntry | undefined {
    const token = Number(id.replace(/^fake-/, ""));
    return this.ports.get(token);
  }

  private emit(type: PortEvent["type"], entry: PortEntry): void {
    const event: PortEvent = { type, port: this.record(entry) };
    for (const client of this.clients) setTimeout(() => client(event), 0);
  }

  // SerialTransport.

  async getPorts(): Promise<PortRecord[]> {
    await nextTask();
    return [...this.ports.values()].map((e) => this.record(e));
  }

  async requestPort(filters: UsbFilter[]): Promise<PortRecord> {
    void filters;
    await nextTask();
    if (this.selected === null || !this.ports.has(this.selected.token)) {
      throw new BridgeError("NotFoundError", "No port selected by the user.");
    }
    return this.record(this.selected);
  }

  async forget(id: string): Promise<void> {
    await nextTask();
    const entry = this.entry(id);
    if (entry === undefined) return;
    this.ports.delete(entry.token);
    if (entry.fake.isOpen) entry.fake.closePort();
  }

  async open(id: string, options: OpenOptions): Promise<PortConnection> {
    await nextTask();
    const entry = this.entry(id);
    if (entry === undefined) throw new BridgeError("NetworkError", "Failed to open serial port.");
    if (entry.fake.isOpen) throw new BridgeError("NetworkError", "Failed to open serial port.");
    entry.fake.openPort(options);
    return new FakeConnection(entry.fake);
  }

  watch(listener: (event: PortEvent) => void): void {
    this.clients.add(listener);
  }
}
