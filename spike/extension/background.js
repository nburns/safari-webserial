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
  // Logged over sendNativeMessage so the report doesn't depend on (or exercise) the port under test.
  api.runtime
    .sendNativeMessage("io.burns.WebSerial", { id: -1, op: "log", data: `bg boot=${bootAt} ${JSON.stringify(e)}` })
    .catch((err) => console.warn("spike native log failed", err));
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
    } else if (m && m.userInfo && typeof m.userInfo.flood === "string") {
      onFlood(m.userInfo);
    } else {
      ev({ k: "native-unsolicited", m: JSON.stringify(m).slice(0, 300) });
      const bench = m && m.userInfo && m.userInfo.bench;
      if (typeof bench === "string") runBench(bench);
    }
  });
  native.onDisconnect.addListener(() => {
    ev({ k: "native-disconnect", err: String(api.runtime.lastError && api.runtime.lastError.message) });
    for (const s of [30, 120, 300]) setTimeout(() => ev({ k: "alive-after-disconnect", s }), s * 1000);
    native = null;
    for (const [id, done] of pending) done({ id, error: "native port disconnected" });
    pending.clear();
  });
  return native;
}

// "send-<op>" uses sendNativeMessage (request/response); "<op>" posts on the connectNative port and
// waits for a reply on that port, with a timeout so a missing reply path shows up as an error.
async function nativeCall(op, data) {
  if (op.startsWith("send-")) {
    const res = await api.runtime.sendNativeMessage("io.burns.WebSerial", { id: 0, op: op.slice(5), data });
    if (res && res.error) throw new Error(res.error);
    return res;
  }
  return new Promise((resolve, reject) => {
    const id = nextId++;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`no port reply within 5s for ${op}`));
    }, 5000);
    pending.set(id, (res) => {
      clearTimeout(timer);
      res.error ? reject(new Error(res.error)) : resolve(res);
    });
    nativePort().postMessage({ id, op, data });
  });
}

// App -> extension flood over SFSafariApplication.dispatchMessage; logs once all chunks arrived.
let flood = null;
function onFlood(info) {
  const [iS, countS] = info.flood.split("/");
  const i = Number(iS);
  const count = Number(countS);
  if (i === 0) flood = { t0: performance.now(), firstSentAt: info.sentAt, got: 0, bytes: 0, count };
  if (!flood) return;
  flood.got++;
  flood.bytes += atob(info.data).length;
  if (flood.got === flood.count) {
    const secs = (performance.now() - flood.t0) / 1000;
    ev({ k: "flood", count, bytes: flood.bytes, secs: +secs.toFixed(3), MBps: +(flood.bytes / secs / 1e6).toFixed(2),
         firstLatencyMs: Math.round(Date.now() - flood.firstSentAt - secs * 1000) });
    flood = null;
  }
}

function b64(bytes) {
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

// Background-originated benchmark: background -> appex [-> XPC -> app] -> background, base64 both ways.
async function runBench(spec) {
  const [op, sizeS, nS, inflightS, paceS] = spec.split(":");
  const paceMs = Number(paceS || "0");
  const size = Number(sizeS);
  const n = Number(nS);
  const inflight = Number(inflightS || "1");
  if (op === "sleep" || op === "send-sleep") {
    const t = performance.now();
    try {
      const res = await nativeCall(op === "sleep" ? "sleep" : op, String(size));
      ev({ k: "sleep", ms: size, took: Math.round(performance.now() - t), slept: res.slept });
    } catch (e) {
      ev({ k: "sleep-error", ms: size, took: Math.round(performance.now() - t), err: String(e) });
    }
    return;
  }
  const bytes = new Uint8Array(size);
  for (let i = 0; i < size; i++) bytes[i] = (i * 31 + 7) & 0xff;
  const enc = b64(bytes);
  const samples = [];
  const pids = new Set();
  const errors = [];
  const t0 = performance.now();
  let next = 0;
  const worker = async () => {
    while (next < n) {
      next++;
      if (paceMs > 0) await new Promise((r) => setTimeout(r, paceMs));
      const t = performance.now();
      try {
        const res = await nativeCall(op, enc);
        if (res.data !== enc) throw new Error("payload mismatch");
        if (atob(res.data).length !== size) throw new Error("decoded length mismatch");
        samples.push(performance.now() - t);
        pids.add(res.pid);
      } catch (e) {
        errors.push(String(e));
      }
    }
  };
  await Promise.all(Array.from({ length: inflight }, worker));
  const secs = (performance.now() - t0) / 1000;
  samples.sort((a, b) => a - b);
  const q = (p) => (samples.length ? +samples[Math.min(samples.length - 1, Math.floor(samples.length * p))].toFixed(2) : null);
  const result = { k: "bench", spec, secs: +secs.toFixed(2), ok: samples.length, errors: errors.length, firstError: errors[0] || null,
    p50: q(0.5), p90: q(0.9), p99: q(0.99), max: q(1), MBps: +((size * samples.length) / secs / 1e6).toFixed(2), appexPids: [...pids] };
  // The log call itself can hit the same transient failure; retry so results aren't lost.
  for (let attempt = 0; attempt < 5; attempt++) {
    try {
      await api.runtime.sendNativeMessage("io.burns.WebSerial", { id: -1, op: "log", data: `bg boot=${bootAt} ${JSON.stringify(result)}` });
      return;
    } catch (e) {
      await new Promise((r) => setTimeout(r, 200));
    }
  }
  console.warn("spike bench result lost", result);
}

nativePort();
ev({ k: "boot", sw: typeof window === "undefined" });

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
