import { build } from "esbuild";
import { cpSync, mkdirSync } from "node:fs";

const outdir = "dist";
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
  define: { __WEBSERIAL_DEV__: JSON.stringify(dev) },
  logLevel: "info",
});

cpSync("public", outdir, { recursive: true });
