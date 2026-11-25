import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { TokenBucket } from "../src/background/rate";
import { PublicSuffixList, siteOf } from "../src/background/site";
import { parseCallRequest } from "../src/protocol";

const psl = (name: string) => readFileSync(fileURLToPath(new URL(`../../third_party/psl/${name}`, import.meta.url)), "utf8");
const list = new PublicSuffixList(psl("public_suffix_rules.txt"));

describe("site grouping (ADR 0013)", () => {
  test("matches the Public Suffix List's own vectors", () => {
    let checked = 0;
    for (const line of psl("test_psl.txt").split("\n")) {
      // checkPublicSuffix('a.b.example.com', 'example.com'); ASCII inputs only: origins arrive punycoded.
      const m = /^checkPublicSuffix\((null|'[^']*'), (null|'[^']*')\);/.exec(line);
      if (m === null || m[1] === "null" || !/^[\x00-\x7f]*$/.test(line)) continue;
      const unquote = (s: string) => (s === "null" ? null : s.slice(1, -1));
      expect(list.registrableDomain(unquote(m[1] as string) as string), line).toBe(unquote(m[2] as string));
      checked++;
    }
    expect(checked).toBeGreaterThan(50);
  });

  test("subdomains share a site; separate registrations do not", () => {
    expect(siteOf("https://a.evil.example.com", list)).toBe("example.com");
    expect(siteOf("https://b.evil.example.com:8443", list)).toBe("example.com");
    expect(siteOf("https://alice.github.io", list)).toBe("alice.github.io");
    expect(siteOf("https://x.y.co.uk", list)).toBe("y.co.uk");
    expect(siteOf("http://192.168.1.10:8123", list)).toBe("192.168.1.10");
    expect(siteOf("http://[::1]:8080", list)).toBe("[::1]");
    expect(siteOf("http://localhost:3000", list)).toBe("localhost");
  });
});

describe("fair native budget (ADR 0013)", () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  test("a site with a long queue cannot starve another site's next message", async () => {
    let now = 0;
    const bucket = new TokenBucket(2, 10, () => now);
    const order: string[] = [];
    for (let i = 0; i < 50; i++) void bucket.take("noisy.example").then(() => order.push("noisy"));
    await vi.advanceTimersByTimeAsync(0);
    void bucket.take("quiet.example").then(() => order.push("quiet"));
    for (let t = 1; t <= 3; t++) {
      now = t * 100;
      await vi.advanceTimersByTimeAsync(100);
    }
    // Two burst tokens went to noisy before quiet asked; quiet waits behind at most one more of noisy's.
    expect(order.slice(0, 4)).toContain("quiet");
  });

  test("sending one request at a time does not jump ahead of a backlog", async () => {
    let now = 0;
    const bucket = new TokenBucket(1, 10, () => now);
    const order: string[] = [];
    for (let i = 0; i < 20; i++) void bucket.take("backlog.example").then(() => order.push("backlog"));
    const eager = async () => {
      for (let i = 0; i < 20; i++) {
        await bucket.take("eager.example");
        order.push("eager");
      }
    };
    void eager();
    for (let t = 1; t <= 20; t++) {
      now = t * 100;
      await vi.advanceTimersByTimeAsync(100);
    }
    const first20 = order.slice(0, 20);
    expect(first20.filter((k) => k === "eager").length).toBeLessThanOrEqual(11);
    expect(first20.filter((k) => k === "backlog").length).toBeGreaterThanOrEqual(9);
  });

  test("busy sites share the rate evenly, whatever their queue lengths", async () => {
    let now = 0;
    const bucket = new TokenBucket(1, 10, () => now);
    const served = new Map<string, number>();
    const enqueue = (key: string, n: number) => {
      for (let i = 0; i < n; i++) void bucket.take(key).then(() => served.set(key, (served.get(key) ?? 0) + 1));
    };
    enqueue("a.example", 200);
    enqueue("b.example", 20);
    enqueue("c.example", 20);
    for (let t = 1; t <= 30; t++) {
      now = t * 100;
      await vi.advanceTimersByTimeAsync(100);
    }
    // 31 tokens in 3 s: about a third each.
    for (const key of ["a.example", "b.example", "c.example"]) {
      expect(served.get(key)).toBeGreaterThanOrEqual(10);
      expect(served.get(key)).toBeLessThanOrEqual(11);
    }
    expect(bucket.waiting).toBe(240 - 31);
  });
});

describe("ports.held", () => {
  test("carries at most 256 well-formed handles", () => {
    const port = "0123456789abcdef0123456789abcdef";
    expect(parseCallRequest({ cid: 1, type: "ports.held", body: { ports: [port] } })).toMatchObject({ type: "ports.held" });
    expect(() => parseCallRequest({ cid: 1, type: "ports.held", body: { ports: ["x"] } })).toThrow();
    expect(() => parseCallRequest({ cid: 1, type: "ports.held", body: { ports: Array(257).fill(port) } })).toThrow();
  });
});
