import { describe, expect, it } from "vitest";
import { BridgeError, type CallBody, type CallResult, type CallType } from "../src/protocol";
import { decodeBase64, encodeBase64 } from "../src/protocol/base64";
import { BridgeTransport, type Caller } from "../src/polyfill/bridge-transport";
import { createSerial } from "../src/polyfill/serial";
import type { PortEvent } from "../src/polyfill/transport";

const MAX_WAIT_MS = 40;

interface Mark {
  offset: number;
  index: number;
  name: "BreakError" | "FramingError" | "ParityError" | "BufferOverrunError";
}

interface Grant {
  info: { usbVendorId?: number; usbProductId?: number };
  epoch: number;
  connected: boolean;
}

/** A small model of the app's side of docs/protocol.md, enough to drive one port. */
class FakeApp implements Caller {
  readonly calls: { type: CallType; body: unknown }[] = [];
  rx: number[] = [];
  marks: Mark[] = [];
  private marksAcked = 0;
  /** Everything the device has been sent. */
  tx: number[] = [];
  txCursor = 0;
  credit = 1 << 16;
  /** Called with each run of bytes the device is sent, like firmware answering commands. */
  device: ((bytes: number[]) => void) | null = null;
  private readSeq = 0;
  grants = new Map<string, Grant>();
  private waiters = new Set<() => void>();

  changed(): void {
    const all = [...this.waiters];
    this.waiters.clear();
    for (const w of all) w();
  }

  private hold(ms: number): Promise<void> {
    return new Promise((resolve) => {
      const done = (): void => {
        this.waiters.delete(done);
        clearTimeout(timer);
        resolve();
      };
      const timer = setTimeout(done, ms);
      this.waiters.add(done);
    });
  }

  receive(bytes: number[]): void {
    this.rx.push(...bytes);
    this.changed();
  }

  receiveError(name: Mark["name"]): void {
    this.marks.push({ offset: this.rx.length, index: this.marks.length + 1, name });
    this.changed();
  }

  private watched(): CallResult<"serial.watch">["ports"] {
    return [...this.grants].map(([port, g]) => ({ port, info: g.info, epoch: g.epoch, connected: g.connected }));
  }

  async call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>> {
    this.calls.push({ type, body });
    // A bridge round trip takes a while; meanwhile the page queues more.
    await new Promise((r) => setTimeout(r, 1));
    return (await this.handle(type, body as never)) as CallResult<T>;
  }

  private async read(b: CallBody<"stream.read">): Promise<CallResult<"stream.read">> {
    this.marksAcked = Math.max(this.marksAcked, b.errorsSeen ?? 0);
    // Like the app, only the newest read waits: a newer one ends an older one's hold.
    const seq = ++this.readSeq;
    this.changed();
    for (let attempt = 0; ; attempt++) {
      const mark = this.marks.find((m) => m.index > this.marksAcked);
      const end = mark === undefined ? this.rx.length : Math.min(this.rx.length, mark.offset);
      if (b.offset < end) {
        const data = this.rx.slice(b.offset, Math.min(end, b.offset + b.maxBytes));
        return { offset: b.offset, data: encodeBase64(Uint8Array.from(data)) };
      }
      if (mark !== undefined && b.offset === mark.offset) {
        return {
          offset: b.offset,
          data: "",
          receiveError: { name: mark.name, message: mark.name, index: mark.index },
        };
      }
      if (attempt > 0 || seq !== this.readSeq) return { offset: b.offset, data: "" };
      await this.hold(Math.min(b.waitMs, MAX_WAIT_MS));
      if (seq !== this.readSeq) attempt = 1;
    }
  }

  private async handle(type: CallType, body: never): Promise<unknown> {
    switch (type) {
      case "info":
        return { maxChunkBytes: 1 << 20, maxWaitMs: MAX_WAIT_MS };
      case "port.open":
        return { credit: this.credit };
      case "port.close":
        return {};
      case "stream.read":
        return this.read(body as CallBody<"stream.read">);
      case "stream.write": {
        const b = body as CallBody<"stream.write">;
        const data = decodeBase64(b.data);
        if (b.offset > this.txCursor) throw new BridgeError("InvalidStateError", "write past cursor");
        const fresh = data.subarray(this.txCursor - b.offset, this.txCursor - b.offset + this.credit);
        this.tx.push(...fresh);
        this.txCursor += fresh.length;
        if (fresh.length > 0) this.device?.([...fresh]);
        const written = { offset: this.txCursor, credit: this.credit };
        if (b.read === undefined) return written;
        return { ...written, read: await this.read({ stream: b.stream, ...b.read, waitMs: b.waitMs }) };
      }
      case "port.drain":
        return { drained: true };
      case "port.flushOutput": {
        const b = body as CallBody<"port.flushOutput">;
        this.txCursor = Math.max(this.txCursor, b.offset);
        return { offset: this.txCursor };
      }
      case "port.flushInput": {
        this.marksAcked = this.marks.length;
        return { offset: this.rx.length, errorsSeen: this.marks.length };
      }
      case "serial.getPorts":
        return { ports: [...this.grants].filter(([, g]) => g.connected).map(([port, g]) => ({ port, info: g.info })) };
      case "serial.watch": {
        const b = body as CallBody<"serial.watch">;
        const same = (): boolean => {
          const now = this.watched();
          return (
            now.length === b.known.length &&
            now.every((p) => b.known.some((k) => k.port === p.port && k.epoch === p.epoch && k.connected === p.connected))
          );
        };
        if (same() && b.waitMs > 0) await this.hold(b.waitMs);
        return { ports: this.watched() };
      }
      default:
        throw new BridgeError("NotSupportedError", `fake app has no ${type}`);
    }
  }
}

const PORT = "a".repeat(32);

async function openPort(app: FakeApp) {
  app.grants.set(PORT, { info: { usbVendorId: 0x10c4, usbProductId: 0xea60 }, epoch: 0, connected: true });
  const serial = createSerial({ transport: new BridgeTransport(app), isDetached: () => false });
  const [port] = await serial.getPorts();
  if (port === undefined) throw new Error("no port");
  await port.open({ baudRate: 115200 });
  return { serial, port };
}

async function readAll(reader: ReadableStreamDefaultReader<Uint8Array>, n: number): Promise<number[]> {
  const out: number[] = [];
  while (out.length < n) {
    const { value, done } = await reader.read();
    if (done) break;
    out.push(...value);
  }
  return out;
}

describe("BridgeTransport", () => {
  it("delivers a receive error at its position, then keeps reading after it", async () => {
    const app = new FakeApp();
    const { port } = await openPort(app);
    app.receive([1, 2, 3]);
    app.receiveError("ParityError");
    app.receive([4, 5]);

    let reader = (port.readable as ReadableStream<Uint8Array>).getReader();
    expect(await readAll(reader, 3)).toEqual([1, 2, 3]);
    await expect(reader.read()).rejects.toMatchObject({ name: "ParityError" });
    expect(port.readable).not.toBeNull();
    reader = (port.readable as ReadableStream<Uint8Array>).getReader();
    expect(await readAll(reader, 2)).toEqual([4, 5]);
    // The error was acknowledged to the app, so a resend could not deliver it twice.
    const reads = app.calls.filter((c) => c.type === "stream.read").map((c) => (c.body as { errorsSeen: number }).errorsSeen);
    expect(Math.max(...reads)).toBe(1);
    reader.releaseLock();
    await port.close();
  });

  it("coalesces writes, drains on close, and lands every byte once", async () => {
    const app = new FakeApp();
    const { port } = await openPort(app);
    const writer = (port.writable as WritableStream<Uint8Array>).getWriter();
    const sent: number[] = [];
    for (let i = 0; i < 50; i++) {
      const chunk = Array.from({ length: 100 }, (_, j) => (i * 100 + j) & 0xff);
      sent.push(...chunk);
      void writer.write(Uint8Array.from(chunk));
    }
    await writer.close();
    expect(app.tx).toEqual(sent);
    const writes = app.calls.filter((c) => c.type === "stream.write").length;
    expect(writes).toBeLessThan(50);
    expect(app.calls.some((c) => c.type === "port.drain")).toBe(true);
    await port.close();
  });

  it("brings a command's answer back on the write: one message per exchange", async () => {
    const app = new FakeApp();
    // Firmware that answers each command with its bytes reversed, after the write reaches it.
    app.device = (bytes) => setTimeout(() => app.receive([...bytes].reverse()), 0);
    const { port } = await openPort(app);
    const writer = (port.writable as WritableStream<Uint8Array>).getWriter();
    const reader = (port.readable as ReadableStream<Uint8Array>).getReader();
    await new Promise((r) => setTimeout(r, 5));
    const before = app.calls.length;
    const rounds = 20;
    for (let i = 0; i < rounds; i++) {
      await writer.write(Uint8Array.from([i, 0xaa]));
      expect(await readAll(reader, 2)).toEqual([0xaa, i]);
    }
    const calls = app.calls.slice(before);
    const riders = calls.filter((c) => c.type === "stream.write" && (c.body as { read?: unknown }).read !== undefined);
    expect(riders.length).toBe(rounds);
    expect(calls.filter((c) => c.type === "stream.read").length).toBeLessThanOrEqual(1);
    expect(app.tx.length).toBe(rounds * 2);
    reader.releaseLock();
    writer.releaseLock();
    await port.close();
  });

  it("sends one write larger than bufferSize as one message (an esptool flash block)", async () => {
    const app = new FakeApp();
    app.grants.set(PORT, { info: { usbVendorId: 0x10c4, usbProductId: 0xea60 }, epoch: 0, connected: true });
    const serial = createSerial({ transport: new BridgeTransport(app), isDetached: () => false });
    const [port] = await serial.getPorts();
    if (port === undefined) throw new Error("no port");
    // esptool-js opens with the default bufferSize (255), so the sink copies the block 255 bytes at a time.
    await port.open({ baudRate: 921600 });
    const writer = (port.writable as WritableStream<Uint8Array>).getWriter();
    const block = Uint8Array.from({ length: 16_540 }, (_, i) => i & 0xff);
    const before = app.calls.length;
    await writer.write(block);
    await writer.close();
    const writes = app.calls.slice(before).filter((c) => c.type === "stream.write" && (c.body as { data: string }).data !== "");
    expect(writes.length).toBe(1);
    expect(app.tx).toEqual([...block]);
    await port.close();
  });

  it("abort flushes output past everything the page queued", async () => {
    const app = new FakeApp();
    const { port } = await openPort(app);
    app.credit = 0;
    const writer = (port.writable as WritableStream<Uint8Array>).getWriter();
    await writer.ready;
    await writer.write(new Uint8Array(10));
    await writer.abort(new Error("stop"));
    const flush = app.calls.find((c) => c.type === "port.flushOutput");
    expect(flush?.body).toMatchObject({ offset: 10 });
    expect(port.writable).not.toBeNull();
    await port.close();
  });

  it("turns watch answers into connect and disconnect events, silently for new grants", async () => {
    const app = new FakeApp();
    app.grants.set(PORT, { info: {}, epoch: 0, connected: true });
    const events: PortEvent[] = [];
    const transport = new BridgeTransport(app);
    transport.watch((e) => events.push(e));
    await new Promise((r) => setTimeout(r, 10));

    const other = "b".repeat(32);
    app.grants.set(other, { info: {}, epoch: 0, connected: true });
    app.changed();
    await new Promise((r) => setTimeout(r, 10));
    expect(events).toEqual([]);

    (app.grants.get(PORT) as Grant).connected = false;
    app.changed();
    await new Promise((r) => setTimeout(r, 10));
    Object.assign(app.grants.get(PORT) as Grant, { connected: true, epoch: 1 });
    app.changed();
    await new Promise((r) => setTimeout(r, 10));
    // Unplugged and replugged between two answers: the epoch shows it.
    Object.assign(app.grants.get(other) as Grant, { epoch: 1 });
    app.changed();
    await new Promise((r) => setTimeout(r, 10));

    expect(events.map((e) => `${e.type} ${e.port.id[0]}`)).toEqual([
      "disconnect a",
      "connect a",
      "disconnect b",
      "connect b",
    ]);
  });
});
