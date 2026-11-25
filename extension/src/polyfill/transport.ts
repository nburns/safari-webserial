// What the navigator.serial core needs from whatever serves it. Production: the extension bridge
// (bridge-transport.ts). Tests and the WPT shim: an in-page fake (src/testing/fake-transport.ts). Failures are
// BridgeErrors whose names are Web Serial DOMException names.

/** Spec SerialPortInfo, USB only (Bluetooth service ports are not offered). */
export interface PortInfoRecord {
  usbVendorId?: number;
  usbProductId?: number;
}

/** A port the origin was granted. `id` is opaque and stable for the grant's lifetime. */
export interface PortRecord {
  id: string;
  info: PortInfoRecord;
  connected: boolean;
}

export interface UsbFilter {
  usbVendorId: number;
  usbProductId?: number;
}

export interface OpenOptions {
  baudRate: number;
  dataBits: 7 | 8;
  stopBits: 1 | 2;
  parity: "none" | "even" | "odd";
  bufferSize: number;
  flowControl: "none" | "hardware";
}

export interface OutputSignals {
  dataTerminalReady?: boolean;
  requestToSend?: boolean;
  break?: boolean;
}

export interface InputSignals {
  dataCarrierDetect: boolean;
  clearToSend: boolean;
  ringIndicator: boolean;
  dataSetReady: boolean;
}

/** A granted port became logically connected or disconnected (spec onconnect/ondisconnect). */
export interface PortEvent {
  type: "connect" | "disconnect";
  port: PortRecord;
}

export interface SerialTransport {
  getPorts(): Promise<PortRecord[]>;
  /** Shows the chooser; rejects NotFoundError if the user picks nothing. */
  requestPort(filters: UsbFilter[]): Promise<PortRecord>;
  forget(port: string): Promise<void>;
  open(port: string, options: OpenOptions): Promise<PortConnection>;
  /** Starts delivering port events to `listener`; later calls replace nothing and are no-ops. */
  watch(listener: (event: PortEvent) => void): void;
}

/** One open port. Each call may reject with a BridgeError named after the Web Serial DOMException. */
export interface PortConnection {
  /**
   * Resolves with at least one received byte and at most `maxBytes`. Rejects with a receive error (BreakError,
   * FramingError, ParityError, BufferOverrunError, UnknownError: reading may continue afterwards) or
   * NetworkError (fatal: the device is gone). An aborted `signal` rejects with AbortError and loses no data.
   */
  read(maxBytes: number, signal: AbortSignal): Promise<Uint8Array>;
  /** Resolves once the bytes are queued for transmission. An aborted `signal` rejects with AbortError. */
  write(bytes: Uint8Array, signal: AbortSignal): Promise<void>;
  /** Resolves once everything written so far has been transmitted. */
  drain(): Promise<void>;
  /** Drops received bytes and receive errors not yet read. */
  discardInput(): Promise<void>;
  /** Drops written bytes not yet transmitted. */
  discardOutput(): Promise<void>;
  setSignals(signals: OutputSignals): Promise<void>;
  getSignals(): Promise<InputSignals>;
  close(): Promise<void>;
}
