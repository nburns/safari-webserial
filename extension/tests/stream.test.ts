import { describe, expect, test } from "vitest";
import { StreamReader, StreamWriter, type Caller } from "../src/polyfill/stream";
import type { CallBody, CallResult, CallType } from "../src/protocol";
import { decodeBase64, encodeBase64 } from "../src/protocol/base64";

const negotiated = { maxChunkBytes: 8, maxWaitMs: 1000 };

/** In-memory stand-in for the app's loopback stream: accepts up to `capacity` unread bytes. */
class FakeApp implements Caller {
  readonly buffer: number[] = [];
  base = 0;
  readonly writes: number[] = [];
  private resolveWrite: (() => void) | null = null;
  private spaceWaiters: (() => void)[] = [];
  gate: Promise<void> | null = null;

  constructor(private readonly capacity: number) {}

  hold(): void {
    this.gate = new Promise((r) => (this.resolveWrite = r));
  }
  release(): void {
    this.resolveWrite?.();
    this.gate = null;
  }

  async call<T extends CallType>(type: T, body: CallBody<T>): Promise<CallResult<T>> {
    if (type === "stream.write") {
      if (this.gate) await this.gate;
      const b = body as CallBody<"stream.write">;
      // Like the app: a write that finds no room is held until a read frees some.
      if (this.buffer.length >= this.capacity) await new Promise<void>((r) => this.spaceWaiters.push(r));
      const data = decodeBase64(b.data);
      const end = this.base + this.buffer.length;
      const skip = end - b.offset;
      const fresh = Array.from(data.subarray(skip));
      const room = this.capacity - this.buffer.length;
      const accepted = fresh.slice(0, room);
      this.buffer.push(...accepted);
      if (data.length > 0) this.writes.push(data.length);
      return { offset: end + accepted.length, credit: room - accepted.length } as CallResult<T>;
    }
    if (type === "stream.read") {
      const b = body as CallBody<"stream.read">;
      this.buffer.splice(0, b.offset - this.base);
      this.base = b.offset;
      if (this.buffer.length < this.capacity) for (const w of this.spaceWaiters.splice(0)) w();
      const out = Uint8Array.from(this.buffer.slice(0, b.maxBytes));
      return { offset: b.offset, data: encodeBase64(out) } as CallResult<T>;
    }
    throw new Error(`unexpected ${type}`);
  }
}

describe("StreamWriter", () => {
  test("coalesces writes queued behind an in-flight write, capped by the negotiated max", async () => {
    const app = new FakeApp(1024);
    const writer = new StreamWriter(app, "s", negotiated, 1024, 1000);
    app.hold();
    const first = writer.write(Uint8Array.of(1));
    const rest = [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12].map((x) => writer.write(Uint8Array.of(x)));
    app.release();
    await Promise.all([first, ...rest]);
    expect(app.writes).toEqual([1, 8, 3]);
    expect(app.buffer).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
  });

  test("never sends more than the app's credit, and resumes when credit returns", async () => {
    const app = new FakeApp(3);
    const writer = new StreamWriter(app, "s", negotiated, 3, 1000);
    const reader = new StreamReader(app, "s", negotiated, 1000);
    const done = writer.write(Uint8Array.of(1, 2, 3, 4, 5));
    await new Promise((r) => setTimeout(r, 0));
    expect(app.writes[0]).toBe(3);
    expect(Math.max(...app.writes)).toBeLessThanOrEqual(3);
    const got: number[] = [];
    while (got.length < 5) got.push(...(await reader.read(3)));
    await done;
    expect(got).toEqual([1, 2, 3, 4, 5]);
  });
});

describe("StreamReader", () => {
  test("acks by offset and caps each pull at min(maxChunkBytes, credit)", async () => {
    const app = new FakeApp(64);
    const writer = new StreamWriter(app, "s", negotiated, 64, 1000);
    await writer.write(Uint8Array.from({ length: 20 }, (_, i) => i));
    const reader = new StreamReader(app, "s", negotiated, 1000);
    expect((await reader.read(100)).length).toBe(8);
    expect((await reader.read(5)).length).toBe(5);
    expect(app.base).toBe(8);
    expect(Array.from(await reader.read(100))).toEqual([13, 14, 15, 16, 17, 18, 19]);
  });
});
