# ADR 0007: Native-message size ceilings and long-held requests

Status: accepted (2026-11-24)

## Context

Bridge protocol v1 (`docs/protocol.md`) negotiates `maxChunkBytes` as the minimum of the extension's and the app's ceilings, and reads data by pulling: a `stream.read` request is held by the app until data arrives (ADR 0006). M1 had to measure two things Safari does not document:

1. The largest message Safari carries on each leg, in each direction.
2. Whether Safari keeps a native request open for tens of seconds and still delivers its reply.

Setup: macOS 27.0.1, Safari 27.0.1, notarized Release build with dev hooks (`WEBSERIAL_DEV=1`), MV3 service-worker background (ADR 0005). Every probe ran the full chain (page → MessagePort → content script → `runtime.Port` → background → `connectNative` port → appex → XPC → app) using protocol v1 requests, with base64 payloads in JSON. Timings are page-side unless noted; appex-side timings come from the unified log.

## Findings: message size

Probes: `echo` (same size both ways), and `stream.write` to an unopened stream, which carries a large request and gets a small error reply from the app (the request direction alone).

| Leg and direction | Payload | base64 chars | Result |
| --- | --- | --- | --- |
| content → background (`runtime.Port`) | 47 MiB | 65.7 M | delivered |
| content → background (`runtime.Port`) | 48 MiB | 67.1 M | `postMessage` throws synchronously: "exceeded the maximum allowed length" |
| background → app (native request) | 47 MiB | 65.7 M | delivered (the app rejected it by size, as designed) |
| app → background (native reply) | 32 MiB | 43.7 M | delivered |
| app → background (native reply) | 40 MiB | 55.9 M | silently dropped |

- The `runtime.Port` limit is about 64 MiB of serialized message (the 48 MiB payload is exactly 64 MiB of base64 before the envelope). It fails loudly and synchronously.
- The native reply limit lies between 43.7 M and 55.9 M characters. It fails silently: the appex completed the request 1.5 s after it began and Safari logged the completion, but the background never received the reply, and the same happened on all three attempts. There is no error to catch; only a timeout reveals it.
- Large messages are slow: `echo` round trips took 24 ms at 64 KiB, 197 ms at 1 MiB, 359 ms at 2 MiB, 538 ms at 4 MiB, 2.6 s at 16 MiB and 15.6 s at 32 MiB (about 4 MB/s of base64 each way). The first 8 MiB echo took 22 s because it overran the then-current per-attempt timeout (5 s + 1 ms per 10,000 characters) and was retried.

## Findings: held requests

`stream.read` on an empty loopback stream, with the app's hold cap raised to 120 s for the test. The background's per-attempt timeout is 5 s plus the hold.

| Hold | Result |
| --- | --- |
| 20 s | delivered after 21.2 s at the appex; see "hidden tab" below |
| 30 s, 45 s, 60 s | delivered end to end in 31.9 s, 48.0 s, 63.5 s |
| 90 s | Safari kept the request open and completed it after 95.3 s, but that overran the 95 s attempt timeout; all three attempts raced the same way (`NetworkError`) |

- Safari keeps a native request open for at least 115 s and delivers its reply (see "Verification"): there is no Safari-side limit on hold time in this range. A pending native request also keeps the service worker alive past the idle teardown seen in ADR 0005 (holds were answered by the same worker, with no reconnect or hello in between).
- The overrun was ours: the app's holds ended 5-6% late (20 s → 21.2 s, 60 s → 63.5 s, 90 s → 95.3 s). `Task.sleep` without an explicit tolerance lets the system coalesce the timer, and a launchd-spawned background app is also subject to App Nap. Long holds therefore ate the 5 s timeout margin. Fixed by giving hold timers a 50 ms tolerance.
- Hidden tab: with the dev tab not visible, the 20 s hold's reply reached Safari after 21.2 s and was never retried (so the background got it in time), but the page saw it only at 79.5 s, when the tab was brought forward. Delivery into a hidden page can be deferred.

Re-run with the tolerance fix: see the table in "Verification" below.

## Decision

- **Extension ceiling `EXTENSION_MAX_CHUNK_BYTES` = 16 MiB**, half of the largest reply seen delivered, because reply overruns fail silently. `MAX_DATA_BYTES` (any `data` field, `echo` included) is the same, on both sides.
- **App ceiling `maxChunkBytes` = 1 MiB.** Not a Safari limit but a latency budget: a 1 MiB message costs about 100 ms each way, which bounds how long a small control message can queue behind bulk data, and at the ~10 messages/s pacing of ADR 0006 still allows ~10 MiB/s, about 100x the fastest common baud rate. Hello therefore negotiates 1 MiB today; chunks below that adapt to load (`docs/protocol.md`, "Streams").
- **App hold cap `maxWaitMs` = 20 s.** Holds of 60-95 s work, but a lost held reply costs hold + 5 s before the retry, so shorter holds recover faster; 20 s also stays under the 49 s idle teardown, so the worker's liveness never depends on a pending request. At one idle pull per 20 s per stream, idle traffic stays far below the rate cap.
- **Per-attempt timeout** = 5 s + hold + 1 ms per 1000 base64 characters (about 1 MB/s, a quarter of the observed rate), so a large message is never mistaken for a lost one.
- Hold timers use an explicit 50 ms tolerance.

## Consequences

- Reply-size overruns are silent, so nothing may ever send more than the negotiated `maxChunkBytes` in a reply. The app enforces its own ceiling on reads and rejects oversized writes with `DataError`.
- Hold time is not a Safari constraint; it can be tuned later (M6 perf pass) without protocol changes.
- The app needs to opt out of App Nap while ports are open (M2) so data wake-ups are not coalesced like the hold timers were.
- Pages in hidden tabs may receive replies late. M4's streams must not treat page-side lateness as loss (offsets already make that safe) and M5 should test reads in a background tab.

## Verification

Holds after the tolerance fix (app cap 120 s):

| Hold | Result |
| --- | --- |
| 20 s, 60 s, 90 s, 115 s | delivered end to end in 20.04 s, 60.05 s, 90.05 s, 115.05 s (visible tab), first attempt each |

The 115 s hold outlived both idle teardown times in ADR 0005 (~49 s, and ~100 s with an open content-script port), answered by the same worker.
