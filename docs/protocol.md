# Bridge protocol

Version 1 (pre-alpha, unstable). Defined in `extension/src/protocol` (TypeScript) and mirrored by `app/SerialCore/Sources/Bridge` (Swift). Any wire change bumps `PROTOCOL_VERSION` / `BridgeProtocol.version` and updates this document.

```
page world (polyfill)  ──MessagePort──  content script  ──runtime.Port──  background
   "call" envelope                       "call" envelope                     │
                                                                    connectNative port
                                                                     "native" envelope (JSON)
                                                                             │
                                          app (Bridge) ──XPC (same JSON)── appex (opaque relay)
```

## Principles

- Strict validation on every hop that receives from a less trusted one: content script (from the page), background (from the content script), app (from the appex). Unknown fields, unknown types, wrong JSON types, non-integers, out-of-range values and malformed base64 are errors, never ignored.
- Origins are attached by the background from browser-asserted `sender` metadata (`sender.url`, cross-checked with `sender.origin` when present). Pages never state their own origin. The app keys all state on it.
- Binary data is standard padded base64 (RFC 4648 section 4) in JSON on every leg. The XPC hop carries the same JSON bytes; the appex does not parse beyond reading `id` to address a relay-failure reply.
- Every request is idempotent, so any layer may resend it after a timeout or a dropped connection (ADR 0006).
- The app never pushes. Everything app-to-page is the reply to a request (ADR 0005, ADR 0006).

## Page channel

The content script (isolated world) and the polyfill (MAIN world) are both injected at `document_start`, in secure contexts only, before any page script runs. The content script creates a `MessageChannel` and posts `{type: "webserial.channel", nonce}` to its own window with `port2` transferred. The polyfill's capture-phase `message` listener claims the first such handshake, stops its propagation, removes itself, and keeps the port in a closure.

- `nonce` is 128 random bits, fresh per document (per navigation). It identifies the channel; the security property comes from the port itself: messages on a `MessagePort` are visible only to its holder, unlike `window.postMessage`, which every listener on the window sees.
- The content script never listens to `window` messages, so page scripts cannot inject into the relay.
- The extension declares no `web_accessible_resources`, so pages cannot fingerprint it by resource URL.
- Release builds expose nothing to the page until M4's `navigator.serial`. Dev builds (`WEBSERIAL_DEV=1`) expose `window.__webserialDev` for end-to-end testing.

## Call envelope (polyfill ↔ content ↔ background)

```
request  {cid, type, body}
reply    {cid, type: "result", body}
         {cid, type: "error", error: {name, message}}
```

`cid` is a positive safe integer chosen by the polyfill, unique per channel. At most 64 calls may be in flight per channel (`MAX_CALLS_IN_FLIGHT`, enforced by both the content script and the background); excess calls fail with `InvalidStateError`. The content script validates the request fully, forwards it unchanged on its `runtime.Port` (name `"webserial"`), and resends in-flight calls (at most twice) if the background worker is torn down and the port disconnects. The background validates again, answers `info` itself, and forwards everything else as a native request.

## Native envelope (background ↔ appex ↔ app)

```
request  {v: 1, id, type, origin, body}      origin omitted for hello only
reply    {v: 1, id, type: "result", body}
         {v: 1, id, type: "error", error: {name, message}}
```

- `id`: positive safe integer, fresh for every send, including resends. A reply whose `id` is unknown (it belongs to an attempt that already timed out) is dropped.
- `origin`: serialized `http(s)` origin, as `URL.origin` produces it. The background and the app each reject origins that are not potentially trustworthy with `SecurityError` (ADR 0002; insecure-origin exceptions arrive with M3).
- JSON on the native leg and over XPC is written without escaping `/`, which would otherwise grow base64 by up to 2x. Error messages are capped at 500 characters by the app.
- A request the app cannot parse gets a `DataError` reply carrying its `id` if the `id` was readable, else `id: 0`, which the extension drops (the request then times out).

## Types

| type | leg | request body | result body |
| --- | --- | --- | --- |
| `info` | call | `{}` | `{maxChunkBytes, maxWaitMs}` (from the background's hello) |
| `hello` | native | `{maxChunkBytes}` (extension ceiling) | `{maxChunkBytes, maxWaitMs}` |
| `echo` | both | `{data}` | `{data}` (same bytes) |
| `loopback.open` | both | `{stream}` | `{credit}` |
| `stream.write` | both | `{stream, offset, data, waitMs}` | `{offset, credit}` |
| `stream.read` | both | `{stream, offset, maxBytes, waitMs}` | `{offset, data}` |
| `stream.close` | both | `{stream}` | `{}` |

`stream` is 32 lowercase hex characters (128 random bits) chosen by the page-side polyfill, so `open` is idempotent; the app scopes it to `origin`, so another origin naming the same id sees no stream (same-origin documents share a namespace, as they share a principal). `loopback.open` creates a stream whose written bytes come back on read: the M1 test fixture for flow control, which M2/M4 reuse for serial ports. `stream.close` on an unknown stream succeeds (idempotent).

## Negotiation

On every new native port the background sends `hello` before anything else, carrying its ceiling `EXTENSION_MAX_CHUNK_BYTES`. The app replies with `min(extension ceiling, app ceiling)` and its maximum hold time `maxWaitMs`. Neither side ever puts more than `maxChunkBytes` of payload in a stream message. A worker restart re-negotiates on its new port.

Current values (ADR 0007, which records the measurements behind them): extension ceiling 16 MiB (half the largest native reply Safari was seen to deliver; larger replies are dropped silently), app ceiling 1 MiB (a latency budget), so hello negotiates 1 MiB; `maxWaitMs` 20 s. `MAX_DATA_BYTES`, the cap on any `data` field including `echo`, is 16 MiB on both sides.

## Streams

Both directions use absolute byte offsets, which make every resend idempotent even when it coalesces differently from the original.

- **Write** (`stream.write`): `data` holds the bytes starting at `offset`. The app accepts the part it has not seen (bytes before its write cursor are duplicates and are skipped), up to its free space, and replies with its new write cursor (`offset`) and remaining `credit` in bytes. A write that starts past the cursor is `InvalidStateError`. The sender keeps unacknowledged bytes and resends from the acknowledged offset.
- **Read** (`stream.read`): `offset` is the first byte the reader has not consumed; it acknowledges and releases everything before it. `maxBytes` is the reader's credit. The reply carries the bytes from `offset`, at most `min(maxBytes, maxChunkBytes)`. A lost reply is recovered by re-reading from the same offset. A read behind an earlier acknowledgement (a stale, superseded pull) gets an empty reply.
- **Holds**: a read with no data, or a write with no credit (including an empty write, which asks for credit), is held until it can make progress or `min(waitMs, maxWaitMs)` elapses, then answered (empty data, or the unchanged cursor). A newer held request on the same stream and direction releases the older one. The background's per-attempt timeout adds `waitMs` to the base timeout, so a hold is never mistaken for a loss.
- **Adaptive chunking**: senders keep one request in flight per direction and coalesce everything queued meanwhile into the next message, up to `min(maxChunkBytes, credit)`. Under light load a message carries a few bytes and leaves at once; under heavy load messages grow toward the limit, and the message rate stays bounded by round trips and pacing rather than by the data rate.
- Idle streams (no request for 5 minutes) are closed by the app. Limits: 16 streams per origin, 64 in total.

## Reliability and pacing

- Background per-attempt timeout: 5 s, plus `waitMs` for held requests, plus 1 ms per 1000 base64 characters. Up to 3 attempts with backoff; then `NetworkError`. Error replies from the app are final and never retried.
- Every native send, including hello and resends, takes a token from a bucket of 30 refilled at 10/s, which keeps steady-state traffic within Safari's native-messaging budget (ADR 0006).
- The polyfill has a last-resort deadline of 10x the per-attempt timeout so no call can hang forever.
- The appex resends once over a fresh XPC connection after a connection error (app restart or launchd spawn); otherwise it replies `NetworkError`.

## Errors

`error.name` is one of the Web Serial `DOMException` names (`SecurityError`, `NotFoundError`, `InvalidStateError`, `NetworkError`, `NotSupportedError`, `NotAllowedError`, `AbortError`, `BufferOverrunError`, `BreakError`, `FramingError`, `ParityError`, `UnknownError`) or a bridge-level `DataError` (schema violation) / `TimeoutError` (polyfill deadline). M4 maps them to `DOMException`s 1:1.

## Not yet covered

Control-channel coverage (everything RFC 2217 can express: baud, data bits, parity, stop bits, flow control, DTR/RTS, break, modem line state), port enumeration via the chooser, and grant lifecycle arrive with M2-M4 as new types under the same envelope.
