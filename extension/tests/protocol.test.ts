import { describe, expect, test } from "vitest";
import {
  PROTOCOL_VERSION,
  SchemaError,
  parseCallReply,
  parseCallRequest,
  parseNativeReply,
  parseNativeRequest,
  parseNativeResult,
} from "../src/protocol";
import { decodeBase64, encodeBase64, isBase64 } from "../src/protocol/base64";

const stream = "0123456789abcdef0123456789abcdef";

describe("native request validation", () => {
  const write = {
    v: PROTOCOL_VERSION,
    id: 7,
    type: "stream.write",
    origin: "https://example.com",
    body: { stream, offset: 0, data: "AAEC", waitMs: 1000 },
  };

  test("accepts a well-formed request", () => {
    expect(parseNativeRequest(write)).toEqual(write);
  });

  test.each([
    ["unknown envelope field", { ...write, extra: 1 }],
    ["unknown body field", { ...write, body: { ...write.body, extra: true } }],
    ["missing body field", { ...write, body: { stream, offset: 0, data: "AAEC" } }],
    ["wrong version", { ...write, v: 1 }],
    ["unknown type", { ...write, type: "stream.seek" }],
    ["non-integer offset", { ...write, body: { ...write.body, offset: 1.5 } }],
    ["negative offset", { ...write, body: { ...write.body, offset: -1 } }],
    ["bad base64", { ...write, body: { ...write.body, data: "AAE" } }],
    ["bad stream id", { ...write, body: { ...write.body, stream: "XYZ" } }],
    ["missing origin", { v: PROTOCOL_VERSION, id: 7, type: "stream.write", body: write.body }],
    ["opaque origin", { ...write, origin: "null" }],
    ["origin with path", { ...write, origin: "https://example.com/x" }],
    ["id zero", { ...write, id: 0 }],
    ["array body", { ...write, body: [] }],
  ])("rejects %s", (_name, value) => {
    expect(() => parseNativeRequest(value)).toThrow(SchemaError);
  });

  test("hello must not carry an origin", () => {
    const hello = { v: PROTOCOL_VERSION, id: 1, type: "hello", body: { maxChunkBytes: 1024 } };
    expect(parseNativeRequest(hello)).toEqual(hello);
    expect(() => parseNativeRequest({ ...hello, origin: "https://example.com" })).toThrow(SchemaError);
  });

  test("rejects objects with a non-plain prototype", () => {
    const body = Object.create({ inherited: 1 }) as Record<string, unknown>;
    body["data"] = "";
    expect(() => parseNativeRequest({ ...write, type: "echo", body })).toThrow(SchemaError);
  });
});

describe("replies", () => {
  test("native error reply needs a known DOMException name", () => {
    const ok = { v: PROTOCOL_VERSION, id: 3, type: "error", error: { name: "NotFoundError", message: "gone" } };
    expect(parseNativeReply(ok)).toEqual(ok);
    expect(() => parseNativeReply({ ...ok, error: { name: "Oops", message: "" } })).toThrow(SchemaError);
  });

  test("result bodies are checked against the request type", () => {
    expect(parseNativeResult("hello", { maxChunkBytes: 4096, maxWaitMs: 20000 })).toEqual({
      maxChunkBytes: 4096,
      maxWaitMs: 20000,
    });
    expect(() => parseNativeResult("stream.write", { offset: 1 })).toThrow(SchemaError);
  });

  test("call envelopes are strict too", () => {
    expect(parseCallRequest({ cid: 1, type: "info", body: {} })).toEqual({ cid: 1, type: "info", body: {} });
    expect(() => parseCallRequest({ cid: 1, type: "hello", body: { maxChunkBytes: 1 } })).toThrow(SchemaError);
    expect(() => parseCallReply({ cid: 1, type: "result" })).toThrow(SchemaError);
  });
});

describe("base64", () => {
  test("round-trips every byte value", () => {
    const bytes = Uint8Array.from({ length: 256 }, (_, i) => i);
    expect(decodeBase64(encodeBase64(bytes))).toEqual(bytes);
  });

  test.each(["", "AA==", "AAA=", "AAAA", "+/+/"])("accepts %j", (s) => expect(isBase64(s)).toBe(true));
  test.each(["A", "AA=", "A===", "=AAA", "AA=A", "AA-_", "AA\nA"])("rejects %j", (s) =>
    expect(isBase64(s)).toBe(false),
  );
});
