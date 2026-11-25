import { build } from "esbuild";

// Test tooling only: the WPT harness shim. Written outside extension/dist so it can never ship.
await build({
  entryPoints: { "wpt-shim": "src/testing/wpt-shim.ts" },
  outdir: "../test-harness/dist",
  bundle: true,
  format: "iife",
  target: "safari17",
  define: { __WEBSERIAL_DEV__: "false" },
  logLevel: "info",
});
