# ADR 0005: MV3 service-worker background with a reconnectable native port

Status: accepted (2026-11-24)

## Context

The background script owns the `connectNative` port. The open question from M0 was whether that port survives idle periods, and which background model to use. Preference order, least hacky and most forward-compatible first: MV3 `service_worker` > MV3 `background.scripts` > MV3 `scripts` + `persistent: true` > MV2 persistent page.

Pass criterion for the service worker: either the port survives idle, or Safari tears the worker down on idle and a page message reliably wakes it with a fresh, working native port. No stuck state, no lost requests, no Safari restart. Session state lives in the native app (ADR 0001), so a background that reconnects is acceptable by design.

Measured on macOS 27.0.1 / Safari with notarized Release builds. Background lifecycle was reported to the appex over `sendNativeMessage`, independently of the port under test. Pushes came from the app via `SFSafariApplication.dispatchMessage`.

## Findings

| Variant | Idle behavior |
| --- | --- |
| MV3 `service_worker` (tested) | Worker and native port torn down ~49 s after the last message with no page attached; ~100 s with an open content-script `runtime.Port`, so an open port does not keep it alive. |
| MV3 `background.scripts` (tested) | Native port disconnected ~54 s after the last message. |
| MV2 `persistent: true` page (tested) | Port survived a 6-minute idle soak; pushes at 90 s, 3 min and 6 min idle were all delivered. |
| MV3 `scripts` + `persistent: true` | Not tested by choice: a lower preference, and the service worker passed. |

Service-worker wake and reconnect:

- **Page-initiated wake works.** After teardown, a content-script `runtime.connect` and message started a new worker (new boot timestamp), which opened a fresh `connectNative` port. Wake-to-reply took 96 ms; the first native + XPC round trip after wake took 8 ms. This was checked twice: after a 3-minute soak, and again after the post-measurement teardown.
- **Native-initiated wake does not exist.** After teardown, `dispatchMessage` from the app completes with `error == nil`, but the message is silently dropped and does not start the worker. The same holds for MV3 `background.scripts`.
- **One appex process per Safari instance.** A single appex process served every port, every `sendNativeMessage` call, and successive worker lifetimes. It survived worker teardown and was replaced only when Safari relaunched or the extension was reinstalled. Safari Technology Preview was not tested; per ADR 0001 it has its own appex process.

## Decision

Use an MV3 `background.service_worker`. The background is a stateless relay that treats the native port as disposable:

- Open the `connectNative` port lazily on the first request after (re)start, and reopen it on demand after `onDisconnect`.
- Keep no session state in the worker. Port ownership, grants and read buffers live in the app; anything the worker needs after a restart is fetched from the app.
- All app→extension traffic is answered or pulled by a background-initiated request (ADR 0006). The app never relies on `dispatchMessage` reaching a live worker, because a dropped push is indistinguishable from a delivered one.
- Content scripts reconnect their `runtime.Port` when it disconnects. In-flight page requests at teardown are failed and retried by sequence number (ADR 0006), never silently dropped.

## Consequences

- `extension/public/manifest.json` uses `"background": { "service_worker": "background.js" }`. The esbuild IIFE output loads as a classic worker; the code must not touch `window` or the DOM.
- During active transfers, continuous traffic keeps the worker alive. An idle open serial port with no traffic can outlive the worker. The app keeps the device open and buffers reads, and the next page request wakes the worker and resumes. M1 must verify this end to end with real `ReadableStream` reads.
- MV2 persistent pages remain a measured fallback if Safari changes worker lifetime semantics, at the cost of an MV2 manifest.
