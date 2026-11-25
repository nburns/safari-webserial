// Dev builds only (WEBSERIAL_DEV=1): page-visible hooks for driving the bridge end to end. Release builds
// strip this module, so shipped pages see no non-standard globals.
import type { CallBody, CallType } from "../protocol";
import { decodeBase64, encodeBase64 } from "../protocol/base64";
import type { PageBridge } from "./bridge";
import { StreamReader, StreamWriter, newStreamId } from "./stream";

declare const __WEBSERIAL_BUILD_ID__: string;

function pattern(size: number, seed: number): Uint8Array {
  const out = new Uint8Array(size);
  for (let i = 0; i < size; i++) out[i] = (i * 31 + seed) & 0xff;
  return out;
}

function equal(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

export function installDevHooks(bridge: PageBridge, nonce: string): void {
  const echo = async (size: number) => {
    const sent = pattern(size, size & 0xff);
    const t0 = performance.now();
    const res = await bridge.call("echo", { data: encodeBase64(sent) });
    const ms = performance.now() - t0;
    return { size, ms: Math.round(ms), ok: equal(decodeBase64(res.data), sent) };
  };

  const hooks = {
    nonce,
    /** When this polyfill was bundled: Safari can keep running an older copy after a reinstall. */
    buildId: __WEBSERIAL_BUILD_ID__,
    /** Raw bridge call, for probing the protocol directly. */
    call: <T extends CallType>(type: T, body: CallBody<T>) => bridge.call(type, body),
    info: () => bridge.call("info", {}),
    /** Native-leg rate probe (ADR 0013): {perSecond, seconds, bytes, holds}. */
    probe: (spec: { perSecond: number; seconds: number; bytes: number; holds: number }) =>
      bridge.devCall("dev.probe", spec, (spec.seconds + 60) * 1000),
    /** Makes the background worker's process 400 MB larger, to find it for a kill test (ADR 0013). */
    ballast: () => bridge.devCall("dev.ballast", {}, 10_000),
    echo,
    async echoSweep(sizes: number[]) {
      const out = [];
      for (const size of sizes) {
        try {
          out.push(await echo(size));
        } catch (err) {
          out.push({ size, error: `${(err as Error).name}: ${(err as Error).message}` });
        }
      }
      return out;
    },
    /** Holds one stream.read open on an empty loopback stream for up to `ms`. */
    async hold(ms: number) {
      const negotiated = await bridge.call("info", {});
      const stream = newStreamId();
      await bridge.call("loopback.open", { stream });
      const reader = new StreamReader(bridge, stream, negotiated, ms);
      const t0 = performance.now();
      try {
        const bytes = await reader.read(1);
        return { requestedMs: ms, maxWaitMs: negotiated.maxWaitMs, elapsedMs: Math.round(performance.now() - t0), bytes: bytes.length };
      } catch (err) {
        return { requestedMs: ms, elapsedMs: Math.round(performance.now() - t0), error: `${(err as Error).name}: ${(err as Error).message}` };
      } finally {
        await bridge.call("stream.close", { stream });
      }
    },
    /**
     * Offers `writeSize`-byte writes every `intervalMs` for `durationMs` (a serial-like trickle) through a
     * loopback, reading concurrently. Shows chunk size following the offered load.
     */
    async trickle(writeSize: number, intervalMs: number, durationMs: number) {
      const negotiated = await bridge.call("info", {});
      const stream = newStreamId();
      const { credit } = await bridge.call("loopback.open", { stream });
      const writer = new StreamWriter(bridge, stream, negotiated, credit, negotiated.maxWaitMs);
      const reader = new StreamReader(bridge, stream, negotiated, negotiated.maxWaitMs);
      let offered = 0;
      let received = 0;
      let done = false;
      const writes: Promise<void>[] = [];
      const t0 = performance.now();
      try {
        const reading = (async () => {
          while (!done || received < offered) {
            received += (await reader.read(1 << 20)).length;
          }
        })();
        while (performance.now() - t0 < durationMs) {
          writes.push(writer.write(pattern(writeSize, offered & 0xff)));
          offered += writeSize;
          await new Promise((r) => setTimeout(r, intervalMs));
        }
        done = true;
        await Promise.all(writes);
        const secs = (performance.now() - t0) / 1000;
        // The reader's last pull may sit out a full hold before noticing it is done.
        await reading;
        return {
          offeredBytesPerSec: Math.round(offered / secs),
          received,
          messagesPerSec: +((writer.stats.messages + reader.stats.messages) / secs).toFixed(1),
          avgWriteChunk: Math.round(writer.stats.bytes / Math.max(1, writer.stats.messages)),
          avgReadChunk: Math.round(reader.stats.bytes / Math.max(1, reader.stats.messages)),
          writes: writer.stats,
          reads: reader.stats,
        };
      } finally {
        await bridge.call("stream.close", { stream });
      }
    },
    /** Streams `total` bytes through a native loopback in `writeSize` writes and verifies them. */
    async loopback(total: number, writeSize = 4096, readCredit = 1 << 20) {
      const negotiated = await bridge.call("info", {});
      const stream = newStreamId();
      const { credit } = await bridge.call("loopback.open", { stream });
      const writer = new StreamWriter(bridge, stream, negotiated, credit, negotiated.maxWaitMs);
      const reader = new StreamReader(bridge, stream, negotiated, negotiated.maxWaitMs);
      const sent = pattern(total, 7);
      const received = new Uint8Array(total);
      const t0 = performance.now();
      try {
        const writes: Promise<void>[] = [];
        for (let i = 0; i < total; i += writeSize) writes.push(writer.write(sent.subarray(i, i + writeSize)));
        let got = 0;
        while (got < total) {
          const bytes = await reader.read(Math.min(readCredit, total - got));
          received.set(bytes, got);
          got += bytes.length;
        }
        await Promise.all(writes);
        const secs = (performance.now() - t0) / 1000;
        const messages = writer.stats.messages + reader.stats.messages;
        return {
          total,
          ok: equal(received, sent),
          secs: +secs.toFixed(3),
          MBps: +(total / secs / 1e6).toFixed(2),
          messagesPerSec: +(messages / secs).toFixed(1),
          negotiated,
          writes: writer.stats,
          reads: reader.stats,
        };
      } finally {
        await bridge.call("stream.close", { stream });
      }
    },
  };
  Object.defineProperty(window, "__webserialDev", { value: Object.freeze(hooks) });
}
