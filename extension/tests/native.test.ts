import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { NativeLink } from "../src/background/native";
import { TokenBucket } from "../src/background/rate";
import { BridgeError, EXTENSION_MAX_CHUNK_BYTES, PROTOCOL_VERSION } from "../src/protocol";
import { FakePort, installBrowserGlobal } from "./fakes";

const ORIGIN = "https://example.com";

function setup() {
  const ports: FakePort[] = [];
  const link = new NativeLink({
    connect: () => {
      const p = new FakePort();
      ports.push(p);
      return p as unknown as browser.runtime.Port;
    },
    bucket: new TokenBucket(1000, 1000),
    log: () => undefined,
  });
  const current = () => ports[ports.length - 1] as FakePort;
  const answerHello = (max = 65536) => {
    const hello = current().last();
    expect(hello).toMatchObject({ v: PROTOCOL_VERSION, type: "hello", body: { maxChunkBytes: EXTENSION_MAX_CHUNK_BYTES } });
    expect(hello).not.toHaveProperty("origin");
    current().reply({ v: PROTOCOL_VERSION, id: hello["id"], type: "result", body: { maxChunkBytes: max, maxWaitMs: 20000 } });
  };
  return { link, ports, current, answerHello };
}

beforeEach(() => {
  installBrowserGlobal();
  vi.useFakeTimers();
});
afterEach(() => vi.useRealTimers());

describe("NativeLink", () => {
  test("says hello first, then sends requests with the page origin", async () => {
    const { link, current, answerHello } = setup();
    const result = link.request("echo", { data: "AAAA" }, ORIGIN);
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(0);
    const req = current().last();
    expect(req).toMatchObject({ v: PROTOCOL_VERSION, type: "echo", origin: ORIGIN, body: { data: "AAAA" } });
    current().reply({ v: PROTOCOL_VERSION, id: req["id"], type: "result", body: { data: "AAAA" } });
    await expect(result).resolves.toEqual({ data: "AAAA" });
    await expect(link.negotiated()).resolves.toEqual({ maxChunkBytes: 65536, maxWaitMs: 20000 });
  });

  test("resends with a fresh id after a timeout and ignores the late reply", async () => {
    const { link, current, answerHello } = setup();
    const result = link.request("echo", { data: "" }, ORIGIN);
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(0);
    const first = current().last();
    await vi.advanceTimersByTimeAsync(5000 + 250);
    const second = current().last();
    expect(second["id"]).not.toBe(first["id"]);
    expect(second["body"]).toEqual(first["body"]);
    current().reply({ v: PROTOCOL_VERSION, id: first["id"], type: "result", body: { data: "AAAA" } });
    current().reply({ v: PROTOCOL_VERSION, id: second["id"], type: "result", body: { data: "" } });
    await expect(result).resolves.toEqual({ data: "" });
  });

  test("held reads get their hold time on top of the base timeout", async () => {
    const { link, current, answerHello } = setup();
    const body = { stream: "0".repeat(32), offset: 0, maxBytes: 10, waitMs: 30000 };
    const result = link.request("stream.read", body, ORIGIN);
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(34_000);
    const req = current().last();
    expect(current().sent.filter((m) => m["type"] === "stream.read")).toHaveLength(1);
    current().reply({ v: PROTOCOL_VERSION, id: req["id"], type: "result", body: { offset: 0, data: "" } });
    await expect(result).resolves.toEqual({ offset: 0, data: "" });
  });

  test("gives up with NetworkError after bounded attempts", async () => {
    const { link, answerHello } = setup();
    const result = link.request("echo", { data: "" }, ORIGIN);
    const settled = expect(result).rejects.toMatchObject({ name: "NetworkError" });
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(60_000);
    await settled;
  });

  test("reconnects and re-negotiates when the port drops mid-request", async () => {
    const { link, ports, current, answerHello } = setup();
    const result = link.request("echo", { data: "AAAA" }, ORIGIN);
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(0);
    current().drop("worker suspended");
    await vi.advanceTimersByTimeAsync(250);
    expect(ports).toHaveLength(2);
    answerHello();
    await vi.advanceTimersByTimeAsync(0);
    const req = current().last();
    expect(req["type"]).toBe("echo");
    current().reply({ v: PROTOCOL_VERSION, id: req["id"], type: "result", body: { data: "AAAA" } });
    await expect(result).resolves.toEqual({ data: "AAAA" });
  });

  test("error replies are final and keep their DOMException name", async () => {
    const { link, current, answerHello } = setup();
    const result = link.request("stream.close", { stream: "0".repeat(32) }, ORIGIN);
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(0);
    const req = current().last();
    current().reply({ v: PROTOCOL_VERSION, id: req["id"], type: "error", error: { name: "NotFoundError", message: "no stream" } });
    await expect(result).rejects.toEqual(new BridgeError("NotFoundError", "no stream"));
    expect(current().sent).toHaveLength(2);
  });

  test("a malformed result is a DataError, not a success", async () => {
    const { link, current, answerHello } = setup();
    const result = link.request("echo", { data: "" }, ORIGIN);
    await vi.advanceTimersByTimeAsync(0);
    answerHello();
    await vi.advanceTimersByTimeAsync(0);
    current().reply({ v: PROTOCOL_VERSION, id: current().last()["id"], type: "result", body: { data: 5 } });
    await expect(result).rejects.toMatchObject({ name: "DataError" });
  });

  test("rejects an app that negotiates above our ceiling", async () => {
    const { link, answerHello } = setup();
    const negotiated = link.negotiated();
    const settled = expect(negotiated).rejects.toMatchObject({ name: "DataError" });
    await vi.advanceTimersByTimeAsync(0);
    answerHello(EXTENSION_MAX_CHUNK_BYTES + 1);
    await settled;
  });
});

describe("TokenBucket", () => {
  test("allows a burst, then paces to the refill rate", async () => {
    let now = 0;
    const bucket = new TokenBucket(3, 10, () => now);
    let granted = 0;
    for (let i = 0; i < 5; i++) void bucket.take().then(() => granted++);
    await vi.advanceTimersByTimeAsync(0);
    expect(granted).toBe(3);
    now = 100;
    await vi.advanceTimersByTimeAsync(100);
    expect(granted).toBe(4);
    now = 200;
    await vi.advanceTimersByTimeAsync(100);
    expect(granted).toBe(5);
  });
});

describe("NativeLink negotiation", () => {
  beforeEach(() => {
    installBrowserGlobal();
    vi.useFakeTimers();
  });
  afterEach(() => vi.useRealTimers());

  test("info retries a hello lost to a port drop and never leaks internal errors", async () => {
    const { link, ports, current, answerHello } = setup();
    const negotiated = link.negotiated();
    await vi.advanceTimersByTimeAsync(0);
    current().drop("appex recycled");
    await vi.advanceTimersByTimeAsync(250);
    expect(ports).toHaveLength(2);
    answerHello();
    await expect(negotiated).resolves.toEqual({ maxChunkBytes: 65536, maxWaitMs: 20000 });
  });

  test("info fails with NetworkError when hello is never answered", async () => {
    const { link } = setup();
    const negotiated = link.negotiated();
    const settled = expect(negotiated).rejects.toMatchObject({ name: "NetworkError" });
    await vi.advanceTimersByTimeAsync(60_000);
    await settled;
  });
});
