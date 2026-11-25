import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { ChooserTracker, isPopupSender, serveUiPort } from "../src/background/ui";
import { PopupController, type View } from "../src/popup/model";
import { UiClient } from "../src/popup/client";
import { originLabel } from "../src/popup/origin";
import {
  BridgeError,
  CALL_TYPES,
  PROTOCOL_VERSION,
  SchemaError,
  UI_TYPES,
  nativeTypeNeedsOrigin,
  parseCallRequest,
  parseNativeRequest,
  parseUiRequest,
  type UiType,
} from "../src/protocol";
import { FakePort, installBrowserGlobal } from "./fakes";

const EXT = "ext";
const POPUP = "safari-web-extension://abc-123/popup.html";
const session = "0123456789abcdef0123456789abcdef";
const device = "fedcba9876543210fedcba9876543210";
const port = "11111111111111111111111111111111";

describe("pages cannot reach extension UI requests", () => {
  test("no ui.* type is a page call, and page calls are refused on the popup's schema", () => {
    for (const type of UI_TYPES) {
      expect(CALL_TYPES).not.toContain(type);
      expect(() => parseCallRequest({ cid: 1, type, body: {} })).toThrow(SchemaError);
    }
    expect(() => parseUiRequest({ cid: 1, type: "serial.getPorts", body: {} })).toThrow(SchemaError);
    expect(() => parseUiRequest({ cid: 1, type: "echo", body: { data: "" } })).toThrow(SchemaError);
  });

  test("ui.* travel natively without an origin; adding one is a schema error", () => {
    for (const type of UI_TYPES.filter((t) => t !== "ui.context")) {
      expect(nativeTypeNeedsOrigin(type as Exclude<UiType, "ui.context">)).toBe(false);
    }
    const select = { session, device, remember: false };
    expect(() => parseNativeRequest({ v: PROTOCOL_VERSION, id: 1, type: "ui.chooser.select", body: select })).not.toThrow();
    expect(() =>
      parseNativeRequest({ v: PROTOCOL_VERSION, id: 1, type: "ui.chooser.select", origin: "https://a.example", body: select }),
    ).toThrow(SchemaError);
  });

  test("only this extension's popup page may open the ui port", () => {
    expect(isPopupSender({ id: EXT, url: POPUP }, EXT, POPUP)).toBe(true);
    expect(isPopupSender({ id: EXT, url: `${POPUP}?x=1`, tab: { id: 4 } }, EXT, POPUP)).toBe(true);
    // A content script reports its page's URL; a page cannot be the extension's origin.
    expect(isPopupSender({ id: EXT, url: "https://evil.example/popup.html", tab: { id: 4 }, frameId: 0 }, EXT, POPUP)).toBe(false);
    expect(isPopupSender({ id: EXT, url: "safari-web-extension://abc-123/other.html" }, EXT, POPUP)).toBe(false);
    expect(isPopupSender({ id: EXT, url: "safari-web-extension://other-ext/popup.html" }, EXT, POPUP)).toBe(false);
    expect(isPopupSender({ id: "other", url: POPUP }, EXT, POPUP)).toBe(false);
    expect(isPopupSender({ id: EXT }, EXT, POPUP)).toBe(false);
    expect(isPopupSender(undefined, EXT, POPUP)).toBe(false);
  });
});

describe("ChooserTracker", () => {
  test("badges the requesting tab until its last request settles", () => {
    const changes: [number, boolean][] = [];
    const t = new ChooserTracker((tab, waiting) => changes.push([tab, waiting]));
    expect(t.note(7, "https://a.example", "r1")).toBe(true);
    expect(t.note(7, "https://a.example", "r1")).toBe(false);
    expect(t.pendingOrigin(7)).toBe("https://a.example");
    expect(t.pendingOrigin(8)).toBeNull();
    expect(t.pendingOrigin(undefined)).toBeNull();
    t.settle("https://a.example", "r1");
    expect(t.pendingOrigin(7)).toBeNull();
    expect(changes).toEqual([
      [7, true],
      [7, false],
    ]);
  });
});

function relay() {
  const port = new FakePort();
  const calls: { type: string; body: unknown; origin: string | null }[] = [];
  const answers = new Map<string, unknown>();
  const link = {
    request: (type: string, body: unknown, origin: string | null) => {
      calls.push({ type, body, origin });
      const answer = answers.get(type);
      return answer instanceof Error ? Promise.reject(answer) : Promise.resolve(answer ?? {});
    },
  };
  const tracker = new ChooserTracker(() => undefined);
  serveUiPort(port as unknown as browser.runtime.Port, { link: link as never, tracker, log: () => undefined });
  return { port, calls, answers, tracker };
}

describe("serveUiPort", () => {
  beforeEach(() => installBrowserGlobal());

  test("relays ui calls natively without an origin and answers ui.context itself", async () => {
    const r = relay();
    r.tracker.note(3, "https://a.example", "req");
    r.port.reply({ cid: 1, type: "ui.context", body: { tabId: 3 } });
    r.port.reply({ cid: 2, type: "ui.state", body: {} });
    await vi.waitFor(() => expect(r.port.sent).toHaveLength(2));
    expect(r.port.sent[0]).toEqual({ cid: 1, type: "result", body: { pendingOrigin: "https://a.example" } });
    expect(r.calls).toEqual([{ type: "ui.state", body: {}, origin: null }]);
  });

  test("closing the popup cancels the chooser sessions it opened", async () => {
    const r = relay();
    r.answers.set("ui.chooser.open", { session, origin: "https://a.example", devices: [], guardMs: 0, ttlMs: 1000 });
    r.port.reply({ cid: 1, type: "ui.chooser.open", body: { origin: "https://a.example" } });
    await vi.waitFor(() => expect(r.port.sent).toHaveLength(1));
    r.port.drop("popup closed");
    expect(r.calls.at(-1)).toEqual({ type: "ui.chooser.cancel", body: { session }, origin: null });
  });

  test("a session that ended with a selection is not cancelled on close", async () => {
    const r = relay();
    r.answers.set("ui.chooser.open", { session, origin: "https://a.example", devices: [], guardMs: 0, ttlMs: 1000 });
    r.port.reply({ cid: 1, type: "ui.chooser.open", body: { origin: "https://a.example" } });
    r.port.reply({ cid: 2, type: "ui.chooser.select", body: { session, device, remember: false } });
    await vi.waitFor(() => expect(r.port.sent).toHaveLength(2));
    r.port.drop("popup closed");
    expect(r.calls.map((c) => c.type)).toEqual(["ui.chooser.open", "ui.chooser.select"]);
  });

  test("errors keep their name; malformed calls drop the port", async () => {
    const r = relay();
    r.answers.set("ui.revoke", new BridgeError("InvalidStateError", "nope"));
    r.port.reply({ cid: 1, type: "ui.revoke", body: { port } });
    await vi.waitFor(() => expect(r.port.sent).toHaveLength(1));
    expect(r.port.sent[0]).toEqual({ cid: 1, type: "error", error: { name: "InvalidStateError", message: "nope" } });
    r.port.reply({ cid: 2, type: "serial.getPorts", body: {} });
    expect(r.port.disconnected).toBe(true);
    expect(r.calls).toHaveLength(1);
  });
});

type Handler = (body: never) => unknown;

function controller(handlers: Partial<Record<UiType, Handler>>) {
  const calls: { type: UiType; body: unknown }[] = [];
  const views: View[] = [];
  let closed = 0;
  const c = new PopupController({
    call: (async (type: UiType, body: unknown) => {
      calls.push({ type, body });
      const handler = handlers[type];
      if (handler === undefined) throw new Error(`unexpected ${type}`);
      return handler(body as never);
    }) as never,
    render: (v) => views.push(v),
    close: () => closed++,
    pollMs: 1000,
    log: () => undefined,
  });
  return { c, calls, views, closed: () => closed };
}

const state = (over: Record<string, unknown> = {}) => ({ grants: [], pending: [], problems: [], ...over });
const opened = (origin = "https://a.example", guardMs = 500, insecure = false) => ({
  session,
  origin,
  insecure,
  devices: [{ device, name: "CP2102", detail: "Silicon Labs · 10C4:EA60 · cu.usbserial-0001" }],
  guardMs,
  ttlMs: 10_000,
});

describe("PopupController chooser", () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  test("shows the tab's chooser with the requesting origin, nothing selected, Connect armed only after the guard", async () => {
    const t = controller({
      "ui.context": () => ({ pendingOrigin: "http://ha.lan:8123" }),
      "ui.state": () => state({ pending: ["https://b.example", "http://ha.lan:8123"] }),
      "ui.chooser.open": () => opened("http://ha.lan:8123", 500, true),
      "ui.chooser.poll": () => ({ devices: opened().devices }),
      "ui.chooser.select": () => ({}),
    });
    await t.c.start(5);
    expect(t.calls[0]).toEqual({ type: "ui.context", body: { tabId: 5 } });
    const v = t.c.current;
    expect(v).toMatchObject({ kind: "chooser", origin: "http://ha.lan:8123", host: "ha.lan:8123", insecure: true, selected: null });
    t.c.choose(device);
    expect(t.c.canConnect()).toBe(false);
    await t.c.connect();
    expect(t.calls.map((c) => c.type)).not.toContain("ui.chooser.select");
    await vi.advanceTimersByTimeAsync(500);
    expect(t.c.canConnect()).toBe(true);
    t.c.setRemember(true);
    await t.c.connect();
    expect(t.calls.at(-1)).toEqual({ type: "ui.chooser.select", body: { session, device, remember: true } });
    expect(t.closed()).toBe(1);
  });

  test("the warning follows the app's insecure tag, and granting under it is allowed", async () => {
    const t = controller({
      "ui.context": () => ({ pendingOrigin: "http://192.168.2.136:8765" }),
      "ui.state": () => state({ pending: ["http://192.168.2.136:8765"] }),
      "ui.chooser.open": () => opened("http://192.168.2.136:8765", 0, true),
      "ui.chooser.select": () => ({}),
    });
    await t.c.start(1);
    expect(t.c.current).toMatchObject({ kind: "chooser", host: "192.168.2.136:8765", insecure: true, remember: false });
    t.c.choose(device);
    t.c.setRemember(true);
    expect(t.c.canConnect()).toBe(true);
    await t.c.connect();
    expect(t.calls.at(-1)).toEqual({ type: "ui.chooser.select", body: { session, device, remember: true } });
  });

  test("secure origins get no warning", async () => {
    for (const origin of ["https://a.example", "http://localhost:8080", "http://127.0.0.1:3000"]) {
      const t = controller({
        "ui.context": () => ({ pendingOrigin: origin }),
        "ui.state": () => state({ pending: [origin] }),
        "ui.chooser.open": () => opened(origin, 0, false),
      });
      await t.c.start(1);
      expect(t.c.current, origin).toMatchObject({ kind: "chooser", origin, insecure: false });
    }
  });

  test("a device the app never offered cannot be chosen", async () => {
    const t = controller({
      "ui.context": () => ({ pendingOrigin: null }),
      "ui.state": () => state({ pending: ["https://a.example"] }),
      "ui.chooser.open": () => opened("https://a.example", 0),
    });
    await t.c.start();
    t.c.choose("99999999999999999999999999999999");
    expect(t.c.canConnect()).toBe(false);
  });

  test("polls keep the list current and drop a vanished selection", async () => {
    let devices = opened().devices;
    const t = controller({
      "ui.context": () => ({ pendingOrigin: "https://a.example" }),
      "ui.state": () => state({ pending: ["https://a.example"] }),
      "ui.chooser.open": () => opened("https://a.example", 0),
      "ui.chooser.poll": () => ({ devices }),
    });
    await t.c.start(1);
    t.c.choose(device);
    devices = [];
    await vi.advanceTimersByTimeAsync(1000);
    expect(t.c.current).toMatchObject({ kind: "chooser", devices: [], selected: null });
  });

  test("Cancel dismisses through the app and closes the popup", async () => {
    const t = controller({
      "ui.context": () => ({ pendingOrigin: "https://a.example" }),
      "ui.state": () => state({ pending: ["https://a.example"] }),
      "ui.chooser.open": () => opened(),
      "ui.chooser.cancel": () => ({}),
    });
    await t.c.start(1);
    await t.c.cancel();
    expect(t.calls.at(-1)).toEqual({ type: "ui.chooser.cancel", body: { session } });
    expect(t.closed()).toBe(1);
  });

  test("an ended session falls back to the management view", async () => {
    let pending = ["https://a.example"];
    const t = controller({
      "ui.context": () => ({ pendingOrigin: null }),
      "ui.state": () => state({ pending }),
      "ui.chooser.open": () => opened("https://a.example", 0),
      "ui.chooser.poll": () => {
        throw new BridgeError("InvalidStateError", "the chooser session has ended");
      },
    });
    await t.c.start();
    pending = [];
    await vi.advanceTimersByTimeAsync(1000);
    expect(t.c.current.kind).toBe("manage");
  });

  test("with several requests waiting and none for this tab, it lists them instead of picking one", async () => {
    const t = controller({
      "ui.context": () => ({ pendingOrigin: null }),
      "ui.state": () => state({ pending: ["https://a.example", "https://b.example"] }),
    });
    await t.c.start(2);
    expect(t.c.current).toMatchObject({ kind: "manage", pending: ["https://a.example", "https://b.example"] });
    expect(t.calls.map((c) => c.type)).not.toContain("ui.chooser.open");
  });

  test("an unreachable app is shown as an error, not an empty list", async () => {
    const t = controller({
      "ui.context": () => ({ pendingOrigin: null }),
      "ui.state": () => {
        throw new BridgeError("NetworkError", "WebSerial app unavailable (is it disabled in Login Items?)");
      },
    });
    await t.c.start();
    expect(t.c.current).toEqual({ kind: "error", message: "WebSerial app unavailable (is it disabled in Login Items?)" });
  });
});

describe("PopupController management", () => {
  const grant = (inUse: boolean) => ({ port, origin: "https://a.example", name: "CP2102", remembered: false, inUse, usbVendorId: 0x10c4, usbProductId: 0xea60 });

  test("revoking a port in use needs confirmation", async () => {
    let grants = [grant(true)];
    const t = controller({
      "ui.context": () => ({ pendingOrigin: null }),
      "ui.state": () => state({ grants }),
      "ui.revoke": () => {
        grants = [];
        return {};
      },
    });
    await t.c.start();
    await t.c.revoke(port);
    expect(t.c.current).toMatchObject({ kind: "manage", confirmRevoke: port });
    expect(t.calls.map((c) => c.type)).not.toContain("ui.revoke");
    await t.c.revoke(port);
    expect(t.calls.filter((c) => c.type === "ui.revoke")).toEqual([{ type: "ui.revoke", body: { port } }]);
    expect(t.c.current).toMatchObject({ kind: "manage", sites: [], confirmRevoke: null });
  });

  test("an idle port is revoked at once", async () => {
    const t = controller({ "ui.context": () => ({ pendingOrigin: null }), "ui.state": () => state({ grants: [grant(false)] }), "ui.revoke": () => ({}) });
    await t.c.start();
    await t.c.revoke(port);
    expect(t.calls.filter((c) => c.type === "ui.revoke")).toHaveLength(1);
  });
});

describe("origin labels", () => {
  test("keep the scheme apart from the host, so start-truncating the host never hides plain HTTP", () => {
    expect(originLabel("http://ha.lan:8123")).toEqual({ scheme: "http://", host: "ha.lan:8123" });
    expect(originLabel("https://a.example")).toEqual({ scheme: "https://", host: "a.example" });
    expect(originLabel("https://[::1]:8443")).toEqual({ scheme: "https://", host: "[::1]:8443" });
  });
});

describe("UiClient", () => {
  beforeEach(() => installBrowserGlobal());

  test("validates replies and fails in-flight calls when the background restarts", async () => {
    const ports: FakePort[] = [];
    const client = new UiClient(() => {
      const p = new FakePort();
      ports.push(p);
      return p as unknown as browser.runtime.Port;
    });
    const first = client.call("ui.state", {});
    const p = ports[0] as FakePort;
    p.reply({ cid: 1, type: "result", body: { grants: "nope" } });
    await expect(first).rejects.toMatchObject({ name: "DataError" });
    const second = client.call("ui.state", {});
    p.drop("worker gone");
    await expect(second).rejects.toMatchObject({ name: "NetworkError" });
    const third = client.call("ui.state", {});
    expect(ports).toHaveLength(2);
    (ports[1] as FakePort).reply({ cid: 3, type: "result", body: state() });
    await expect(third).resolves.toEqual(state());
  });

  test("a chooser reply without the app's insecure tag is refused", async () => {
    const p = new FakePort();
    const client = new UiClient(() => p as unknown as browser.runtime.Port);
    const missing: Record<string, unknown> = { ...opened() };
    delete missing["insecure"];
    const call = client.call("ui.chooser.open", { origin: "https://a.example" });
    p.reply({ cid: 1, type: "result", body: missing });
    await expect(call).rejects.toMatchObject({ name: "DataError" });
    const ok = client.call("ui.chooser.open", { origin: "http://ha.lan" });
    p.reply({ cid: 2, type: "result", body: opened("http://ha.lan", 500, true) });
    await expect(ok).resolves.toMatchObject({ insecure: true });
  });
});
