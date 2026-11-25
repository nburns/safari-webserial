// Localhost harness for running the vendored Web Serial WPT suites in Safari (test tooling, never shipped).
// Serves third_party/wpt like wptserve would for these tests: .any.js/.window.js wrappers, META scripts, and
// the shared resources. Every HTML page gets the WPT shim first, the way the extension injects its polyfill at
// document_start. Results are POSTed back and written to test-harness/results/.
//
//   node test-harness/server.mjs [port]     then open http://localhost:<port>/
//
// Needs `npm run build:testing` in extension/ first (writes test-harness/dist/wpt-shim.js).

import { createServer } from "node:http";
import { existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { dirname, extname, join, normalize, relative } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const wpt = join(here, "../third_party/wpt");
const upstream = join(wpt, "upstream");
const chromium = join(wpt, "chromium");
const resultsDir = join(here, "results");
const port = Number(process.argv[2] ?? 8765);

const SHIM = '<script src="/harness/wpt-shim.js"></script>';

const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".idl": "text/plain; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json",
  ".bin": "application/octet-stream",
};

/** URL path -> file, mirroring a WPT checkout (Chromium's tests live at /wpt_internal/serial/). */
function resolvePath(pathname) {
  if (pathname === "/resources/WebIDLParser.js") return join(upstream, "resources/webidl2/lib/webidl2.js");
  if (pathname.startsWith("/harness/")) return join(here, "dist", pathname.slice("/harness/".length));
  if (pathname.startsWith("/esptool/firmware/")) return join(here, "firmware", pathname.slice("/esptool/firmware/".length));
  if (pathname.startsWith("/node_modules/")) return join(here, pathname.slice(1));
  if (pathname.startsWith("/wpt_internal/serial/")) return join(chromium, pathname.slice("/wpt_internal/serial/".length));
  return join(upstream, pathname.slice(1));
}

function within(file, root) {
  const rel = relative(root, file);
  return !rel.startsWith("..") && !rel.startsWith("/");
}

function metaScripts(source) {
  return [...source.matchAll(/^\/\/ META: script=(\S+)$/gm)].map((m) => m[1]);
}

function metaTitle(source, fallback) {
  return source.match(/^\/\/ META: title=(.+)$/m)?.[1] ?? fallback;
}

/** wptserve's window wrapper for foo.any.js / foo.window.js. */
function wrapper(scriptPath, source, kind) {
  const scripts = metaScripts(source);
  const lines = [
    "<!doctype html>",
    '<meta charset="utf-8">',
    `<title>${metaTitle(source, scriptPath)}</title>`,
    SHIM,
  ];
  if (kind === "any") {
    lines.push("<script>self.GLOBAL = { isWindow: () => true, isWorker: () => false, isShadowRealm: () => false };</script>");
  }
  lines.push('<script src="/resources/testharness.js"></script>', '<script src="/resources/testharnessreport.js"></script>');
  for (const s of scripts) lines.push(`<script src="${s}"></script>`);
  // automation.js keeps the fake in a global `let`; a later classic script can assign it.
  if (scripts.some((s) => s.endsWith("automation.js"))) {
    lines.push("<script>fakeSerialService = self.__fakeSerialService;</script>");
  }
  lines.push('<div id="log"></div>', `<script src="${scriptPath}"></script>`);
  return lines.join("\n") + "\n";
}

/** Reports every result to the runner (if framed) and to this server. */
const REPORT = `
add_completion_callback((tests, harness) => {
  const result = {
    test: location.pathname,
    harness: { status: harness.status, message: harness.message },
    tests: tests.map((t) => ({ name: t.name, status: t.status, message: t.message })),
  };
  if (window.top !== window) window.top.postMessage({ type: "wpt-result", result }, "*");
  fetch("/results", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(result) })
    .catch((err) => console.error("result upload failed", err));
});
`;

function listTests() {
  const out = [];
  const walk = (root, prefix) => {
    for (const name of readdirSync(root)) {
      const file = join(root, name);
      if (statSync(file).isDirectory()) {
        if (name !== "resources") walk(file, `${prefix}${name}/`);
        continue;
      }
      if (name.endsWith(".any.js")) out.push(`${prefix}${name.replace(/\.js$/, ".html")}`);
      else if (name.endsWith(".window.js")) out.push(`${prefix}${name.replace(/\.js$/, ".html")}`);
      else if (name.endsWith(".html") && !name.endsWith("-manual.https.html")) out.push(`${prefix}${name}`);
    }
  };
  walk(join(upstream, "serial"), "/serial/");
  walk(chromium, "/wpt_internal/serial/");
  return out.sort();
}

function send(res, status, type, body) {
  res.writeHead(status, { "content-type": type, "cache-control": "no-store" });
  res.end(body);
}

const server = createServer((req, res) => {
  const url = new URL(req.url ?? "/", "http://localhost");
  const pathname = decodeURIComponent(url.pathname);

  if (req.method === "POST" && pathname === "/results") {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      try {
        const result = JSON.parse(body);
        mkdirSync(resultsDir, { recursive: true });
        const name = String(result.test).replace(/^\//, "").replaceAll("/", "__");
        writeFileSync(join(resultsDir, `${name}.json`), JSON.stringify(result, null, 2));
        send(res, 204, "text/plain", "");
      } catch (err) {
        send(res, 400, "text/plain", String(err));
      }
    });
    return;
  }
  if (pathname === "/tests.json") return send(res, 200, TYPES[".json"], JSON.stringify(listTests()));
  if (pathname === "/" || pathname === "/index.html") {
    return send(res, 200, TYPES[".html"], readFileSync(join(here, "runner.html")));
  }
  if (pathname.startsWith("/esptool")) {
    if (pathname === "/esptool" || pathname === "/esptool/") {
      return send(res, 200, TYPES[".html"], readFileSync(join(here, "esptool.html")));
    }
  }
  if (pathname === "/espwebtools") return send(res, 200, TYPES[".html"], readFileSync(join(here, "espwebtools.html")));
  if (pathname === "/espwebtools/manifest.json") return send(res, 200, TYPES[".json"], readFileSync(join(here, "espwebtools/manifest.json")));
  if (pathname === "/repl") return send(res, 200, TYPES[".html"], readFileSync(join(here, "repl.html")));
  if (pathname === "/perf") return send(res, 200, TYPES[".html"], readFileSync(join(here, "perf.html")));
  if (pathname === "/exclusive") return send(res, 200, TYPES[".html"], readFileSync(join(here, "exclusive.html")));
  if (pathname === "/resources/testharnessreport.js") {
    return send(res, 200, TYPES[".js"], readFileSync(join(upstream, "resources/testharnessreport.js"), "utf8") + REPORT);
  }

  const wrapped = pathname.match(/^(.*)\.(any|window)\.html$/);
  if (wrapped !== null) {
    const scriptPath = `${wrapped[1]}.${wrapped[2]}.js`;
    const file = resolvePath(scriptPath);
    if (!within(normalize(file), wpt) || !existsSync(file)) return send(res, 404, "text/plain", "not found");
    return send(res, 200, TYPES[".html"], wrapper(scriptPath, readFileSync(file, "utf8"), wrapped[2]));
  }

  const file = normalize(resolvePath(pathname));
  const allowed = within(file, wpt) || within(file, here);
  if (!allowed || !existsSync(file) || statSync(file).isDirectory()) return send(res, 404, "text/plain", "not found");
  const ext = extname(file);
  if (ext === ".html") {
    // Mirrors the extension's document_start injection into every page.
    const html = readFileSync(file, "utf8");
    const doctype = html.match(/^\s*<!doctype[^>]*>/i)?.[0] ?? "";
    return send(res, 200, TYPES[".html"], doctype + "\n" + SHIM + "\n" + html.slice(doctype.length));
  }
  send(res, 200, TYPES[ext] ?? "application/octet-stream", readFileSync(file));
});

server.listen(port, "127.0.0.1", () => console.log(`WPT harness at http://localhost:${port}/`));
