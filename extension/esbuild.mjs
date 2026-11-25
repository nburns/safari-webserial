import { build } from "esbuild";
import { cpSync, mkdirSync } from "node:fs";

// WEBSERIAL_OUTDIR lets tests build elsewhere without touching dist/.
const outdir = process.env.WEBSERIAL_OUTDIR ?? "dist";
mkdirSync(outdir, { recursive: true });

// WEBSERIAL_DEV=1 exposes window.__webserialDev in the page world for end-to-end bridge testing.
const dev = process.env.WEBSERIAL_DEV === "1";

await build({
  entryPoints: {
    background: "src/background/index.ts",
    content: "src/content/index.ts",
    polyfill: "src/polyfill/index.ts",
    popup: "src/popup/index.ts",
  },
  outdir,
  bundle: true,
  format: "iife",
  target: "safari17",
  sourcemap: false,
  // Drops `if (__WEBSERIAL_DEV__)` branches (and what only they use) from release builds; names are kept.
  minifySyntax: true,
  // __WEBSERIAL_BUILD_ID__ is read only by dev hooks (__webserialDev.buildId), to tell whether Safari runs this build.
  define: { __WEBSERIAL_DEV__: JSON.stringify(dev), __WEBSERIAL_BUILD_ID__: JSON.stringify(new Date().toISOString()) },
  // The Public Suffix List rules (third_party/psl), bundled into the background as a string (ADR 0013).
  loader: { ".txt": "text" },
  logLevel: "info",
});

cpSync("public", outdir, { recursive: true });
