// M0 SPIKE: measurement relay. Works as a background page or a service worker.
const api = globalThis.browser;
const bootAt = Date.now();
const events = [];
let native = null;
let nativeOpenedAt = null;
let nextId = 1;
const pending = new Map();

function ev(e) {
  events.push({ t: Date.now(), ...e });
  if (events.length > 500) events.shift();
}

function nativePort() {
  if (native) return native;
  native = api.runtime.connectNative("io.burns.WebSerial");
  nativeOpenedAt = Date.now();
  ev({ k: "native-open" });
  native.onMessage.addListener((m) => {
    const done = m && pending.get(m.id);
    if (done) {
      pending.delete(m.id);
      done(m);
    } else {
      ev({ k: "native-unsolicited", m: JSON.stringify(m).slice(0, 300) });
    }
  });
  native.onDisconnect.addListener(() => {
    ev({ k: "native-disconnect", err: String(api.runtime.lastError && api.runtime.lastError.message) });
    native = null;
    for (const [id, done] of pending) done({ id, error: "native port disconnected" });
    pending.clear();
  });
  return native;
}

nativePort();
ev({ k: "boot" });

api.runtime.onConnect.addListener((port) => {
  ev({ k: "content-connect" });
  port.onMessage.addListener(async (req) => {
    if (req.op === "status") {
      port.postMessage({ rid: req.rid, bootAt, nativeOpenedAt, nativeAlive: native !== null, events });
      return;
    }
    if (req.via === "send") {
      const t = Date.now();
      try {
        const res = await api.runtime.sendNativeMessage("io.burns.WebSerial", { id: 0, op: req.op, data: req.data });
        port.postMessage({ rid: req.rid, ...res, bgMs: Date.now() - t });
      } catch (e) {
        port.postMessage({ rid: req.rid, error: String(e) });
      }
      return;
    }
    const id = nextId++;
    pending.set(id, (res) => port.postMessage({ rid: req.rid, ...res }));
    nativePort().postMessage({ id, op: req.op, data: req.data });
  });
});
