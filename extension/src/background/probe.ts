// Dev builds only (WEBSERIAL_DEV=1): measures how fast the native leg can be driven before Safari starts
// losing requests (ADR 0006, ADR 0013). Bypasses the token bucket and retries on purpose. Release builds
// eliminate this module (the call site is behind __WEBSERIAL_DEV__).
import type { NativeLink } from "./native";

export interface ProbeSpec {
  /** Offered rate, messages per second. */
  perSecond: number;
  /** How long to offer it. */
  seconds: number;
  /** echo payload size in bytes. */
  bytes: number;
  /** Requests kept held (loopback reads, waitMs 20 s) throughout, to see whether parked requests count. At most 4 (the per-site loopback quota). */
  holds: number;
}

export function isProbeSpec(value: unknown): value is ProbeSpec {
  const v = value as Partial<Record<keyof ProbeSpec, unknown>> | null;
  const n = (x: unknown, max: number) => typeof x === "number" && Number.isFinite(x) && x >= 0 && x <= max;
  return v !== null && typeof v === "object" && n(v.perSecond, 1000) && n(v.seconds, 600) && n(v.bytes, 1 << 20) && n(v.holds, 4);
}

function hex(n: number): string {
  return n.toString(16).padStart(32, "0");
}

export async function nativeRateProbe(link: NativeLink, origin: string, spec: ProbeSpec): Promise<unknown> {
  const data = btoa(String.fromCharCode(...new Uint8Array(spec.bytes).map((_, i) => i & 0xff)));
  const portsBefore = link.portsOpened;
  const latencies: number[] = [];
  const failures: Record<string, number> = {};
  const note = (err: unknown) => {
    const key = String((err as Error).message ?? err).replace(/#\d+/, "#").slice(0, 80);
    failures[key] = (failures[key] ?? 0) + 1;
  };

  let holding = true;
  const holders: Promise<void>[] = [];
  for (let h = 0; h < spec.holds; h++) {
    const stream = hex(0xbeef0000 + h);
    holders.push(
      (async () => {
        try {
          await link.probeOnce("loopback.open", { stream }, origin);
          while (holding) await link.probeOnce("stream.read", { stream, offset: 0, maxBytes: 1, waitMs: 20_000 }, origin);
        } catch (err) {
          // A holder that failed stops: retrying at once would add unpaced traffic and skew the measurement.
          note(err);
        }
        await link.probeOnce("stream.close", { stream }, origin).catch(note);
      })(),
    );
  }

  const sends: Promise<void>[] = [];
  const t0 = performance.now();
  const total = Math.round(spec.perSecond * spec.seconds);
  // Service-worker timers clamp to ~110 ms (ADR 0006), so each tick sends what the schedule owes by then.
  while (sends.length < total) {
    const owed = Math.min(total, Math.floor(((performance.now() - t0) / 1000) * spec.perSecond) + 1);
    while (sends.length < owed) {
      sends.push(link.probeOnce("echo", { data }, origin).then((ms) => void latencies.push(ms), note));
    }
    await new Promise((r) => setTimeout(r, 20));
  }
  const offeredSecs = (performance.now() - t0) / 1000;
  await Promise.all(sends);
  holding = false;
  // Holders finish when their current 20 s hold ends.
  await Promise.all(holders);

  latencies.sort((a, b) => a - b);
  const q = (p: number) => Math.round(latencies[Math.min(latencies.length - 1, Math.floor(p * latencies.length))] ?? -1);
  return {
    spec,
    sent: total,
    answered: latencies.length,
    lost: total - latencies.length,
    achievedPerSecond: +(total / offeredSecs).toFixed(1),
    p50: q(0.5),
    p90: q(0.9),
    p99: q(0.99),
    max: Math.round(latencies[latencies.length - 1] ?? -1),
    nativePortsReopened: link.portsOpened - portsBefore,
    failures,
  };
}
