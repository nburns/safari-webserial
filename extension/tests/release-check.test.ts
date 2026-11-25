// The release pipeline's dev-hook gate (scripts/check-release-bundle.sh) must reject a real WEBSERIAL_DEV=1
// bundle and accept a release one; a gate that passes everything would let page-visible hooks ship.

import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

const EXTENSION = join(import.meta.dirname, "..");
const CHECK = join(EXTENSION, "../scripts/check-release-bundle.sh");

function envWithoutDev(): NodeJS.ProcessEnv {
  // eslint-disable-next-line @typescript-eslint/no-unused-vars
  const { WEBSERIAL_DEV, ...env } = process.env;
  return env;
}

function bundle(outdir: string, dev: boolean): void {
  const env = { ...envWithoutDev(), WEBSERIAL_OUTDIR: outdir, ...(dev ? { WEBSERIAL_DEV: "1" } : {}) };
  const res = spawnSync(process.execPath, ["esbuild.mjs"], { cwd: EXTENSION, env, encoding: "utf8" });
  if (res.status !== 0) throw new Error(`esbuild (dev=${dev}) failed: ${res.stderr}`);
}

function check(dir: string, env: NodeJS.ProcessEnv) {
  return spawnSync(CHECK, [dir], { env, encoding: "utf8" });
}

describe("release bundle dev-hook gate", () => {
  let root: string;
  let devDir: string;
  let releaseDir: string;

  beforeAll(() => {
    root = mkdtempSync(join(tmpdir(), "webserial-release-check-"));
    devDir = join(root, "dev");
    releaseDir = join(root, "release");
    bundle(devDir, true);
    bundle(releaseDir, false);
  }, 60_000);

  afterAll(() => rmSync(root, { recursive: true, force: true }));

  it("rejects a WEBSERIAL_DEV=1 bundle", () => {
    const res = check(devDir, envWithoutDev());
    expect(res.status).toBe(1);
    expect(res.stderr).toContain("'__webserialDev' found in");
    expect(res.stderr).toContain("polyfill.js");
    expect(res.stderr).toContain("'dev.probe' found in");
  });

  it("accepts a release bundle", () => {
    const res = check(releaseDir, envWithoutDev());
    expect(res.stderr).toBe("");
    expect(res.status).toBe(0);
  });

  it("refuses to run with WEBSERIAL_DEV set, even on a clean bundle", () => {
    const res = check(releaseDir, { ...envWithoutDev(), WEBSERIAL_DEV: "1" });
    expect(res.status).toBe(1);
    expect(res.stderr).toContain("WEBSERIAL_DEV is set");
  });

  it("fails rather than passing vacuously on a directory without the polyfill", () => {
    const res = check(root, envWithoutDev());
    expect(res.status).toBe(1);
    expect(res.stderr).toContain("no polyfill.js");
  });
});
