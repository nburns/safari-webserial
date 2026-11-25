import { describe, expect, test } from "vitest";
import { InsecureExceptions, EXCEPTIONS_TTL_MS } from "../src/background/exceptions";
import { crossOriginFrameError, senderOrigin } from "../src/background/origin";
import { activationGate } from "../src/content/activation";
import { PROTOCOL_VERSION, SchemaError, parseCallRequest, parseNativeRequest, parseNativeResult } from "../src/protocol";

const port = "0123456789abcdef0123456789abcdef";
const request = "fedcba9876543210fedcba9876543210";

describe("origins come from the browser, frames are restricted", () => {
  const top = { id: "ext", url: "https://a.example/page", frameId: 0, tab: { url: "https://a.example/page" } };

  test("top-level frame", () => {
    expect(senderOrigin(top, "ext")).toBe("https://a.example");
    expect(crossOriginFrameError(top, "https://a.example")).toBeNull();
  });

  test("same-origin subframe is allowed, cross-origin subframe is not", () => {
    const sub = { id: "ext", url: "https://a.example/frame", frameId: 3, tab: { url: "https://a.example/" } };
    expect(crossOriginFrameError(sub, "https://a.example")).toBeNull();
    const foreign = { id: "ext", url: "https://evil.example/", frameId: 3, tab: { url: "https://a.example/" } };
    expect(crossOriginFrameError(foreign, senderOrigin(foreign, "ext"))?.errorName).toBe("SecurityError");
  });

  test("subframe without a known top-level URL fails closed", () => {
    expect(crossOriginFrameError({ id: "ext", url: "https://a.example/", frameId: 2 }, "https://a.example")?.errorName).toBe(
      "SecurityError",
    );
  });

  test("another extension's port is refused", () => {
    expect(() => senderOrigin({ ...top, id: "other" }, "ext")).toThrow();
  });
});

describe("insecure-origin exceptions", () => {
  function setup(list: string[]) {
    let now = 0;
    let fetches = 0;
    let fail = false;
    const ex = new InsecureExceptions(
      () => {
        fetches++;
        return fail ? Promise.reject(new Error("app unreachable")) : Promise.resolve({ insecureOrigins: list });
      },
      () => now,
    );
    return {
      ex,
      advance: (ms: number) => (now += ms),
      fetches: () => fetches,
      failNext: () => (fail = true),
    };
  }

  test("secure origins never ask the app", async () => {
    const s = setup([]);
    expect(await s.ex.allows("https://a.example")).toBe(true);
    expect(await s.ex.allows("http://localhost:8000")).toBe(true);
    expect(s.fetches()).toBe(0);
  });

  test("plain HTTP needs the exact origin in the app's list, refreshed after the TTL", async () => {
    const s = setup(["http://ha.lan:8123"]);
    expect(await s.ex.allows("http://ha.lan:8123")).toBe(true);
    expect(await s.ex.allows("http://ha.lan:8124")).toBe(false);
    expect(await s.ex.allows("http://other.lan")).toBe(false);
    expect(s.fetches()).toBe(1);
    s.advance(EXCEPTIONS_TTL_MS + 1);
    await s.ex.allows("http://other.lan");
    expect(s.fetches()).toBe(2);
  });

  test("an unreachable app is an error, not a silent no", async () => {
    const s = setup([]);
    s.failNext();
    await expect(s.ex.allows("http://ha.lan")).rejects.toThrow("app unreachable");
  });
});

describe("requestPort needs a user gesture", () => {
  const call = (id: string) =>
    parseCallRequest({ cid: 1, type: "serial.requestPort", body: { request: id, filters: [], waitMs: 0 } });

  test("first call needs activation; re-polls of an admitted request do not", () => {
    let active = false;
    const gate = activationGate(() => active);
    expect(gate(call(request))?.errorName).toBe("SecurityError");
    active = true;
    expect(gate(call(request))).toBeNull();
    active = false;
    expect(gate(call(request))).toBeNull();
    expect(gate(call(port))?.errorName).toBe("SecurityError");
  });

  test("other calls are not gated", () => {
    const gate = activationGate(() => false);
    expect(gate(parseCallRequest({ cid: 1, type: "serial.getPorts", body: {} }))).toBeNull();
  });
});

describe("v2 schemas", () => {
  const native = (type: string, body: unknown, origin: string | null = "https://a.example") =>
    parseNativeRequest({ v: PROTOCOL_VERSION, id: 1, type, ...(origin === null ? {} : { origin }), body });

  test("filters: vendor required, product optional, nothing else", () => {
    expect(() => native("serial.requestPort", { request, filters: [{ usbVendorId: 0x10c4 }], waitMs: 0 })).not.toThrow();
    for (const filters of [[{}], [{ usbProductId: 1 }], [{ usbVendorId: 0x10000 }], [{ usbVendorId: 1, extra: 1 }], {}]) {
      expect(() => native("serial.requestPort", { request, filters, waitMs: 0 })).toThrow(SchemaError);
    }
  });

  test("results reveal only handles and USB ids", () => {
    expect(parseNativeResult("serial.requestPort", { status: "pending" })).toEqual({ status: "pending" });
    const granted = { status: "granted", port, info: { usbVendorId: 1, usbProductId: 2 } };
    expect(parseNativeResult("serial.requestPort", granted)).toEqual(granted);
    expect(() => parseNativeResult("serial.requestPort", { ...granted, info: { usbVendorId: 1, path: "/dev/x" } })).toThrow(
      SchemaError,
    );
    expect(() => parseNativeResult("serial.getPorts", { ports: [{ port, info: {}, serialNumber: "x" }] })).toThrow(SchemaError);
    expect(parseNativeResult("serial.getPorts", { ports: [{ port, info: {} }] })).toEqual({ ports: [{ port, info: {} }] });
  });

  test("open options are explicit and spec-valued", () => {
    const options = { port, stream: request, baudRate: 115200, dataBits: 8, stopBits: 1, parity: "none", flowControl: "none" };
    expect(() => native("port.open", options)).not.toThrow();
    for (const bad of [{ dataBits: 6 }, { stopBits: 1.5 }, { parity: "mark" }, { baudRate: 0 }, { flowControl: "software" }]) {
      expect(() => native("port.open", { ...options, ...bad })).toThrow(SchemaError);
    }
    const missing: Record<string, unknown> = { ...options };
    delete missing["baudRate"];
    expect(() => native("port.open", missing)).toThrow(SchemaError);
  });

  test("setSignals fields are optional booleans", () => {
    expect(() => native("port.setSignals", { port, dataTerminalReady: false })).not.toThrow();
    expect(() => native("port.setSignals", { port, dataTerminalReady: 0 })).toThrow(SchemaError);
    expect(() => native("port.setSignals", { port, dataTerminalReady: undefined })).toThrow(SchemaError);
  });

  test("config is the background's own: no origin, not callable by pages", () => {
    expect(() => native("config", {}, null)).not.toThrow();
    expect(() => native("config", {})).toThrow(SchemaError);
    expect(() => parseCallRequest({ cid: 1, type: "config", body: {} })).toThrow(SchemaError);
  });
});
