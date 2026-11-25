// Runs the vendored Chromium Web Serial tests (third_party/wpt/chromium/*.any.js) in Node with the real
// testharness.js, against the polyfill core and the in-page fake transport. The same files run in Safari through
// the localhost harness (third_party/wpt/harness); this is the fast loop and the regression gate for `make test`.
// Window-only tests (iframes, user gestures, GC) and the ones listed in KNOWN_FAILURES are covered there or in
// ADR 0012.

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { createContext, runInContext } from "node:vm";
import { describe, expect, it } from "vitest";
import { createSerial, Serial, SerialPort } from "../src/polyfill/serial";
import { FakeSerialService } from "../src/testing/fake-serial";

const WPT = join(import.meta.dirname, "../../third_party/wpt");
const CHROMIUM = join(WPT, "chromium");

/** Tests that cannot pass in this environment, with the reason (also in ADR 0012). */
const KNOWN_FAILURES: Record<string, string> = {
  "serial_getPorts-mojoServiceUnavailable.https.any.js|getPorts() returns empty list if Mojo service connection fails":
    "Chrome-specific: simulates a Mojo pipe failure.",
};

interface Result {
  name: string;
  status: number;
  message: string | null;
}

const STATUS = ["PASS", "FAIL", "TIMEOUT", "NOTRUN", "PRECONDITION_FAILED"];

function runFile(file: string): Promise<{ results: Result[]; harness: { status: number; message: string | null } }> {
  const service = new FakeSerialService();
  const activation = { isActive: false, hasBeenActive: false };
  const serial = createSerial({ transport: service, isDetached: () => false, hasActivation: () => activation.isActive });
  const context = createContext({
    console,
    setTimeout,
    clearTimeout,
    setInterval,
    clearInterval,
    queueMicrotask,
    structuredClone,
    Promise,
    Event,
    CustomEvent,
    EventTarget,
    DOMException,
    AbortController,
    MessageChannel,
    AbortSignal,
    ReadableStream,
    WritableStream,
    TransformStream,
    ReadableStreamBYOBReader,
    ReadableStreamDefaultReader,
    WritableStreamDefaultWriter,
    ByteLengthQueuingStrategy,
    CountQueuingStrategy,
    TextEncoder,
    TextDecoder,
    TextEncoderStream,
    TextDecoderStream,
    Uint8Array,
    ArrayBuffer,
    DataView,
    Error,
    TypeError,
    RangeError,
    reportError: (err: unknown) => {
      throw err;
    },
    navigator: { serial, userActivation: activation },
    Serial,
    SerialPort,
    location: { search: "", href: `https://localhost/${file}` },
  });
  context["self"] = context;
  context["test_driver"] = {
    bless: async (_desc: string, fn?: () => unknown) => {
      activation.isActive = true;
      try {
        return await fn?.();
      } finally {
        activation.isActive = false;
      }
    },
  };
  const load = (path: string): void => {
    runInContext(readFileSync(path, "utf8"), context, { filename: path });
  };
  return new Promise((resolve) => {
    load(join(WPT, "upstream/resources/testharness.js"));
    runInContext("setup({ explicit_timeout: true });", context);
    (context["add_completion_callback"] as (cb: (tests: Result[], status: Result) => void) => void)((tests, status) =>
      resolve({ results: tests.map((t) => ({ name: t.name, status: t.status, message: t.message })), harness: status }),
    );
    const source = readFileSync(join(CHROMIUM, file), "utf8");
    for (const script of metaScripts(source)) {
      // testdriver needs a document; the stub above stands in for it.
      if (!script.startsWith("/resources/testdriver")) load(resolveScript(script));
    }
    // automation.js keeps the fake in a global `let`; a later classic script can assign it.
    context["__fake"] = service;
    runInContext("fakeSerialService = __fake;", context);
    // automation.js's trustedClick() needs a document and a real click; here it grants transient activation.
    context["__activate"] = () => {
      activation.isActive = true;
      setTimeout(() => (activation.isActive = false), 50);
    };
    runInContext("trustedClick = async () => __activate();", context);
    runInContext(source, context, { filename: join(CHROMIUM, file) });
  });
}

function metaScripts(source: string): string[] {
  return [...source.matchAll(/^\/\/ META: script=(\S+)$/gm)].map((m) => m[1] as string);
}

/** Maps a META script path the way wptserve would for a test in chromium/. */
function resolveScript(path: string): string {
  if (path === "/resources/WebIDLParser.js") return join(WPT, "upstream/resources/webidl2/lib/webidl2.js");
  if (path.startsWith("/")) return join(WPT, "upstream", path);
  return join(CHROMIUM, path);
}

/** Window tests that need nothing but a click, which the trustedClick stand-in provides. */
const WINDOW_TESTS = ["serial_requestPort.https.window.js"];
const files = readdirSync(CHROMIUM).filter((f) => f.endsWith(".any.js") || WINDOW_TESTS.includes(f));

describe("Chromium wpt_internal/serial (Node)", () => {
  for (const file of files) {
    it(file, { timeout: 30_000 }, async () => {
      const { results, harness } = await runFile(file);
      expect(harness.status, harness.message ?? "").toBe(0);
      const unexpected = results
        .filter((r) => r.status !== 0 && KNOWN_FAILURES[`${file}|${r.name}`] === undefined)
        .map((r) => `${STATUS[r.status]}: ${r.name}: ${r.message}`);
      const fixed = results
        .filter((r) => r.status === 0 && KNOWN_FAILURES[`${file}|${r.name}`] !== undefined)
        .map((r) => `unexpected PASS: ${r.name}`);
      expect([...unexpected, ...fixed]).toEqual([]);
    });
  }
});
