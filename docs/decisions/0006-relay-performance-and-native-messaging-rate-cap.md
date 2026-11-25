# ADR 0006: Relay performance budget and Safari's native-messaging rate cap

Status: accepted (2026-11-24)

## Context

M0 measured the full relay with 64 KB payloads (base64 inside JSON on the native-messaging hop) on macOS 27.0.1, Safari with the notarized Release build, MV3 service-worker background (ADR 0005). Paths:

- **Full chain**: page → `postMessage` → content script → `runtime.Port` → service worker → `connectNative` port → appex → XPC → app → back the same way. Driven from a visible, focused localhost tab.
- **Native leg**: the same chain minus page/content, driven from inside the background (MV3 service worker or MV2 page).
- **Push**: app → `SFSafariApplication.dispatchMessage` → background `connectNative` port `onMessage`.
- **XPC only**: sandboxed stand-in client → app (ADR 0003).

Payloads were checked for byte equality on return. Runs below the rate cap (see below) had zero errors unless noted.

## Measurements

| Path | Payload | Mode | p50 | p90 | p99 | Throughput (each way) |
| --- | --- | --- | --- | --- | --- | --- |
| Full chain | 64 B | sequential ×100 | 2 ms | 2 ms | 13 ms | - |
| Full chain | 64 KB | sequential ×100 (3 runs) | 10 ms | 64-106 ms | 119-172 ms | 2.2-3.2 MB/s |
| Full chain | 64 KB | 4 in flight ×100 | - | - | - | 14.5 MB/s |
| Full chain | 64 KB | 8 in flight ×140 | - | - | - | 7.2 MB/s |
| Native leg (SW), via XPC | 64 KB | sequential ×100 | 4 ms | 5 ms | 8 ms | 16.8 MB/s |
| Native leg (SW), appex only | 64 KB | sequential ×100 | 4 ms | 5 ms | 14 ms | 17.1 MB/s |
| Native leg (MV2), via XPC | 64 KB | 4 in flight ×140 | 5 ms | 8 ms | 25 ms | 45 MB/s |
| Native leg (MV2), `sendNativeMessage` | 64 B | sequential ×140 | 1 ms | 2 ms | 3 ms | - |
| Push (app → background) | small | single | ~14 ms | | | - |
| Push (app → background) | 64 KB | serial ×300 | ~60 ms/msg | | | 1.1 MB/s |
| XPC only | 64 KB | sequential ×1000 | 0.08 ms | | 0.17 ms | ~800 MB/s |

Observations:

- The XPC hop is noise (appex-only and via-XPC numbers are the same). The native-messaging hop and the page ↔ content ↔ background `runtime.Port` hop dominate.
- Full-chain 64 KB latency is bimodal: most round trips take ~10 ms, but 10-30% take ~100 ms. The extra ~100 ms comes from the page/content/background hop (it does not occur on the native leg alone, and 64 B full-chain round trips are 2 ms).
- Worst case is still ~25x the bandwidth of the fastest common serial link (921600 baud ≈ 92 KB/s).

## Safari's native-messaging rate cap

Safari creates one extension request (an `NSExtensionContext`) per native message and tears each down a few seconds later. When roughly **150 requests are made within a few seconds**, Safari recycles its connection to the appex:

- **Port path** (`connectNative` + `postMessage`): the request in flight at the recycle is silently lost or delayed (no reply within 5 s; one reply arrived after 14.6 s). No error is raised. Later requests succeed.
- **`sendNativeMessage`**: calls are rejected with `SFErrorDomain error 3` (loading interrupted) for over a second, so a burst loses most of its tail.

| Offered rate, 64 B ×600 (timer-paced; background timers clamp to ~110 ms) | Port path lost | `sendNativeMessage` rejected |
| --- | --- | --- |
| ~9/s | 0 | 0 |
| ~27/s | 9 | 405 |
| ~45/s offered (31/s achieved: each loss stalls 5 s) | 15 | not run |
| ~90/s offered (33/s achieved) | 30 | not run |
| unpaced burst ×300 | 1 | ~150 |

`dispatchMessage` pushes (app → background) at ~17/s ×300 lost nothing. They are not limited in the same way, but they are slow (~60 ms per 64 KB message).

## Decision

- Use the `connectNative` port (not `sendNativeMessage`) for bridge traffic. It degrades by losing a single request instead of rejecting everything for a second.
- Every request on the native leg carries a sequence number and a timeout (start at 5 s), and the relay retries or fails the operation explicitly. The bridge must never assume a native reply will arrive. Writes must be idempotent by sequence number, so a retry cannot duplicate serial output.
- Budget: keep steady-state native traffic at or below ~10 messages/s per Safari instance (raised to 20/s after re-measuring on Safari 27; ADR 0013). Aggregate serial data into large chunks (up to 64 KB) under credit-based flow control instead of one message per read event. At 10 × 64 KB/s that is ~640 KB/s, ~7x the fastest common baud rate.
- Read data flows by background-initiated pull (a pending request answered when data or a timeout arrives) rather than app-initiated `dispatchMessage` push. Pushes are 4-15x slower per message, and are silently dropped when the background is not running (ADR 0005).

## Consequences

- The bridge protocol (`docs/protocol.md`, M1) needs sequence numbers, per-request timeouts, idempotent retry, and chunk aggregation from the first version.
- The long-poll pull model must be confirmed in M1. Safari's handling of a native request held open for tens of seconds was not measured in M0.
- The p90 ~100 ms page-hop latency matters for small-write round trips such as esptool's sync/command exchanges. M1 should measure it with real `ReadableStream`/`WritableStream` traffic, and try transferring `ArrayBuffer`s on the page → content `postMessage` leg before adding workarounds.
