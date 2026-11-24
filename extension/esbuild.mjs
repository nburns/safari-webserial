import { build } from "esbuild";
import { cpSync, mkdirSync } from "node:fs";

const outdir = "dist";
mkdirSync(outdir, { recursive: true });

await build({
  entryPoints: {
    background: "src/background/index.ts",
    content: "src/content/index.ts",
    polyfill: "src/polyfill/index.ts",
  },
  outdir,
  bundle: true,
  format: "iife",
  target: "safari17",
  sourcemap: false,
  logLevel: "info",
});

cpSync("public", outdir, { recursive: true });
