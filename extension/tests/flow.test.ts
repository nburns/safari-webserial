import { describe, expect, test } from "vitest";
import { OutboundBytes, chunkLimit } from "../src/protocol/flow";

const bytes = (...xs: number[]) => Uint8Array.from(xs);

describe("chunkLimit", () => {
  test("is the smaller of negotiated max and credit", () => {
    expect(chunkLimit(65536, 1000)).toBe(1000);
    expect(chunkLimit(4096, 1 << 20)).toBe(4096);
    expect(chunkLimit(4096, 0)).toBe(0);
  });
});

describe("OutboundBytes", () => {
  test("coalesces queued writes across chunk boundaries", () => {
    const q = new OutboundBytes();
    q.push(bytes(1, 2));
    q.push(bytes(3));
    q.push(bytes(4, 5, 6));
    expect(q.peek(100)).toEqual(bytes(1, 2, 3, 4, 5, 6));
    expect(q.peek(4)).toEqual(bytes(1, 2, 3, 4));
  });

  test("partial acks keep offsets absolute", () => {
    const q = new OutboundBytes();
    q.push(bytes(1, 2, 3));
    q.push(bytes(4, 5));
    q.ack(2);
    expect(q.ackedOffset).toBe(2);
    expect(q.queued).toBe(3);
    expect(q.peek(10)).toEqual(bytes(3, 4, 5));
    q.ack(3);
    expect(q.peek(10)).toEqual(bytes(4, 5));
    q.ack(5);
    expect(q.queued).toBe(0);
    expect(q.peek(10)).toEqual(bytes());
  });

  test("acks never move backwards or past the queue", () => {
    const q = new OutboundBytes();
    q.push(bytes(1, 2, 3));
    q.ack(2);
    expect(() => q.ack(1)).toThrow(RangeError);
    q.ack(2);
    expect(q.queued).toBe(1);
    expect(() => q.ack(4)).toThrow(RangeError);
  });
});
