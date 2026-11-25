# Bridge protocol

Version 6 (pre-alpha, unstable). Defined in `extension/src/protocol` (TypeScript) and mirrored by `app/SerialCore/Sources/Bridge` (Swift). Any wire change bumps `PROTOCOL_VERSION` / `BridgeProtocol.version` and updates this document.

```
page world (polyfill)  ──MessagePort──  content script  ──runtime.Port──  background
   "call" envelope                       "call" envelope                     │
                                                                    connectNative port
                                                                     "native" envelope (JSON)
                                                                             │
                                          app (Bridge) ──XPC (same JSON)── appex (opaque relay)

toolbar popup  ──runtime.Port "webserial-ui"──  background  (ui.* requests, same native envelope)
```

## Principles

- Strict validation on every hop that receives from a less trusted one: content script (from the page), background (from the content script), app (from the appex). Unknown fields, unknown types, wrong JSON types, non-integers, out-of-range values, malformed base64 and duplicate object keys are errors, never ignored (the app's JSON parser keeps the first of two equal keys where JavaScript keeps the last, so a duplicate is rejected rather than interpreted; ADR 0013).
- Origins are attached by the background from browser-asserted `sender` metadata (`sender.url`, cross-checked with `sender.origin` when present). Pages never state their own origin. The app keys all state on it: streams, pending choosers, grants and open ports (ADR 0009).
- Pages never see device lists. The only device data that reaches a page is the USB vendor and product ID of a port the origin was granted (`getInfo()`). Device names for the chooser go only to the extension popup, inside a chooser session (ADR 0011).
- Binary data is standard padded base64 (RFC 4648 section 4) in JSON on every leg. The XPC hop carries the same JSON bytes; the appex does not parse beyond reading `id` to address a relay-failure reply.
- Every request is idempotent, so any layer may resend it after a timeout or a dropped connection (ADR 0006).
- The app never pushes. Everything app-to-page is the reply to a request (ADR 0005, ADR 0006).

## Page channel

The content script (isolated world) and the polyfill (MAIN world) are both injected at `document_start`, before any page script runs. In secure contexts the content script hands over the channel at once. On plain-HTTP pages (not cross-origin frames) it first asks the background, with an `info` call, whether the user excepted the origin in the app (ADR 0002); only then does it hand over the channel, so the handshake arrives after page scripts may have started (a page that forges an earlier handshake only talks to itself). The content script creates a `MessageChannel` and posts `{type: "webserial.channel", nonce}` to its own window with `port2` transferred. The polyfill's capture-phase `message` listener claims the first such handshake, stops its propagation, removes itself, and keeps the port in a closure.

- `nonce` is 128 random bits, fresh per document (per navigation). It identifies the channel; the security property comes from the port itself: messages on a `MessagePort` are visible only to its holder, unlike `window.postMessage`, which every listener on the window sees.
- The content script never listens to `window` messages, so page scripts cannot inject into the relay.
- The extension declares no `web_accessible_resources`, so pages cannot fingerprint it by resource URL.
- Release builds expose only `navigator.serial` (and the `Serial`/`SerialPort` interfaces) to the page. Dev builds (`WEBSERIAL_DEV=1`) expose `window.__webserialDev` for end-to-end testing.

## Call envelope (polyfill ↔ content ↔ background)

```
request  {cid, type, body}
reply    {cid, type: "result", body}
         {cid, type: "error", error: {name, message}}
```

`cid` is a positive safe integer chosen by the polyfill, unique per channel; the content script's own messages use ids from the top of the range, so their replies match no page call. The content script rejects the first `serial.requestPort` call for each `request` id with `SecurityError` unless the page has transient user activation (spec); later calls with the same id are re-polls and pass. At most 64 calls may be in flight per channel (`MAX_CALLS_IN_FLIGHT`, enforced by both the content script and the background); excess calls fail with `InvalidStateError`. The content script validates the request fully, forwards it unchanged on its `runtime.Port` (name `"webserial"`), and resends in-flight calls (at most twice) if the background worker is torn down and the port disconnects. The background validates again, checks access (below), answers `info` itself, and forwards everything else as a native request.

Access, checked by the background on every call from browser-asserted metadata only:

- Frames: a frame whose origin differs from its tab's top-level origin (`sender.tab.url`) gets `SecurityError`. The spec's permissions policy defaults to `'self'`; the background cannot see an embedder's `allow="serial"`, so cross-origin frames are refused outright (ADR 0009). A sub-frame whose top-level URL is unknown is refused too.
- Secure contexts: potentially trustworthy origins pass. Plain-HTTP origins pass only if listed by the app's `config` (cached for 10 s). The app enforces the same rule on every request; the background's copy only spares a round trip.

## Native envelope (background ↔ appex ↔ app)

```
request  {v: 6, id, type, origin, body}      origin omitted for hello, config and ui.* only
reply    {v: 6, id, type: "result", body}
         {v: 6, id, type: "error", error: {name, message}}
```

- `id`: positive safe integer, fresh for every send, including resends. A reply whose `id` is unknown (it belongs to an attempt that already timed out) is dropped.
- `origin`: serialized `http(s)` origin, as `URL.origin` produces it. The background and the app each reject origins that are not potentially trustworthy, and not excepted by the user in the app, with `SecurityError` (ADR 0002).
- JSON on the native leg and over XPC is written without escaping `/`, which would otherwise grow base64 by up to 2x. Error messages are capped at 500 characters by the app.
- A request the app cannot parse gets a `DataError` reply carrying its `id` if the `id` was readable, else `id: 0`, which the extension drops (the request then times out).
- When the appex cannot reach the app (after one resend over a fresh XPC connection) it replies `NetworkError` itself, with the request's `id` and `v`, so the failure is final and typed rather than a dropped reply.

## Types

| type | leg | request body | result body |
| --- | --- | --- | --- |
| `info` | call | `{}` | `{maxChunkBytes, maxWaitMs}` (from the background's hello) |
| `ports.held` | call (content script only) | `{ports: [port]}` (at most 256) | `{}` |
| `hello` | native | `{maxChunkBytes}` (extension ceiling) | `{maxChunkBytes, maxWaitMs}` |
| `config` | native | `{}` | `{insecureOrigins: [origin]}` |
| `echo` | both | `{data}` | `{data}` (same bytes) |
| `loopback.open` | both | `{stream}` | `{credit}` |
| `stream.write` | both | `{stream, offset, data, waitMs, read?: {offset, maxBytes, errorsSeen?}}` | `{offset, credit, read?: <stream.read result>, readError?: {name, message}}` |
| `stream.read` | both | `{stream, offset, maxBytes, waitMs, errorsSeen?}` | `{offset, data, receiveError?: {name, message, index}}` |
| `stream.close` | both | `{stream}` | `{}` |
| `serial.requestPort` | both | `{request, filters: [{usbVendorId, usbProductId?}], waitMs}` | `{status: "pending"}` or `{status: "granted", port, info}` |
| `serial.getPorts` | both | `{}` | `{ports: [{port, info}]}` |
| `port.forget` | both | `{port}` | `{}` |
| `port.open` | both | `{port, stream, baudRate, dataBits, stopBits, parity, flowControl}` | `{credit}` |
| `port.close` | both | `{port}` | `{}` |
| `port.setSignals` | both | `{port, dataTerminalReady?, requestToSend?, break?}` (at least one) | `{}` |
| `port.getSignals` | both | `{port}` | `{dataCarrierDetect, clearToSend, ringIndicator, dataSetReady}` |
| `port.flushInput` | both | `{port}` | `{offset, errorsSeen}` |
| `port.flushOutput` | both | `{port, offset}` | `{offset}` |
| `port.drain` | both | `{port, offset, waitMs}` | `{drained}` |
| `serial.watch` | both | `{known: [{port, epoch, connected}] (at most 256), waitMs}` | `{ports: [{port, info, epoch, connected}]}` |

`ports.held` is the content script's own: after its `runtime.Port` reconnects (a new background worker), it re-declares the ports its page holds open, so the new worker still closes them when the page goes away. It is also the answer to the background's `{type: "ports.query"}`, which the background sends to a tab's pages when a navigation starts in it: Safari never disconnects the port of a page whose web process crashed, and a page with open ports that does not answer within 2 s is treated as gone (its ports close). A tab's pages are released when the tab closes, and a new connection from the same frame releases the frame's previous page. The background answers `ports.held` and sends nothing native; the content script refuses it from the page. `info` (the result body field) is `{usbVendorId, usbProductId}` for USB ports and `{}` otherwise (spec `SerialPortInfo`). `config` is the background's own request (no `origin`) and cannot be called from a page. The `ui.*` types are below.

`stream` is 32 lowercase hex characters (128 random bits) chosen by the page-side polyfill, so `open` is idempotent; the app scopes it to `origin`, so another origin naming the same id sees no stream (same-origin documents share a namespace, as they share a principal). `loopback.open` creates a stream whose written bytes come back on read: the M1 test fixture for flow control, which M2/M4 reuse for serial ports. `stream.close` on an unknown stream succeeds (idempotent).

## Popup channel (`ui.*`)

The toolbar popup (`popup.html`) connects a `runtime.Port` named `"webserial-ui"`. The background accepts it only if `sender.id` is this extension and the sender URL's scheme, host and path equal `runtime.getURL("popup.html")`; any other sender is disconnected. Requests use the call envelope (`{cid, type, body}`); a malformed one drops the port. The background answers `ui.context` itself and forwards the rest as native requests **without** an `origin`. The app rejects a `ui.*` request that carries one (`DataError`), and the page call schema contains no `ui.*` type, so no page or content script can reach these (ADR 0011).

| type | request body | result body |
| --- | --- | --- |
| `ui.context` (background only) | `{tabId?}` | `{pendingOrigin: origin \| null}`: the origin waiting on that tab |
| `ui.state` | `{}` | `{grants: [{port, origin, name, remembered, inUse, usbVendorId?, usbProductId?}], insecureOrigins: [origin], pending: [origin], problems: [string]}` |
| `ui.revoke` | `{port}` | `{}` |
| `ui.exception.add` | `{origin}` (plain `http:`, not loopback) | `{}` |
| `ui.exception.remove` | `{origin}` | `{}` |
| `ui.chooser.open` | `{origin}` | `{session, origin, devices: [{device, name, detail}], guardMs, ttlMs}` |
| `ui.chooser.poll` | `{session}` | `{devices}` |
| `ui.chooser.select` | `{session, device, remember}` | `{}` |
| `ui.chooser.cancel` | `{session}` | `{}` |

- `ui.chooser.open` is `NotFoundError` unless `origin` has a pending `serial.requestPort`. It returns a fresh `session` token (32 hex, 128 random bits) and the devices matching that request's filters under opaque per-session `device` ids (32 hex). Opening again replaces the previous token.
- The token is valid while polled: without a `ui.chooser.poll` for `ttlMs` (10 s) it expires (`InvalidStateError`); the page's request stays pending and the popup may open again. Poll results reflect hotplug and keep ids stable.
- `ui.chooser.select` grants only for a live token, at least `guardMs` (500 ms) after it was opened (else `InvalidStateError`), naming a device offered to that token (else `NotFoundError`) that is still present and matches the filters. The page's held `requestPort` then resolves `granted`. `remember` makes the grant persistent.
- `ui.chooser.cancel` ends the request (`NotFoundError` to the page) and is idempotent. The background cancels every session a popup opened when its port disconnects (the popup closed).
- `ui.revoke` and `ui.exception.remove` close affected ports before replying, like every revocation. `ui.exception.add` with an https or loopback origin is `DataError`.
- The background opens the popup (`browser.action.openPopup()`) when a tab's first `requestPort` arrives and badges that tab until it is granted or fails.

## Ports and grants

The full model is in ADR 0009.

- **Handles.** `port` is 32 lowercase hex characters chosen by the app at random when it creates a grant: one handle per (origin, device). It is not derived from the device, so two origins holding the same device cannot correlate their handles. Re-granting a device an origin already holds returns the same handle. A handle another origin holds is `NotFoundError` (`port.open`) or `NetworkError` (other calls) as if it did not exist; `port.forget` of a foreign or unknown handle succeeds and does nothing.
- **requestPort.** `request` is 32 hex characters picked by the polyfill per `requestPort()` call. The first request creates a chooser session and opens the toolbar popup (ADR 0011); like a read, it is held up to `min(waitMs, maxWaitMs)` and answered `{status: "pending"}` until the user decides, and the polyfill re-polls with the same `request` (re-polls and resends attach to the same chooser; a finished request keeps its answer for 60 s). Dismissing the chooser or closing the popup is `NotFoundError` ("No port selected by the user."). One pending request per origin: another `request` from the same origin meanwhile is `InvalidStateError`; other origins wait in the popup's list. A request nobody has re-polled for 45 s is closed (the page went away); there is no other timeout, so a request whose popup was never opened waits for the user, as in Chrome. Filters are matched natively before anything is shown; malformed filters (`{}`, `usbProductId` without `usbVendorId`) are `DataError` here, since the polyfill raises the spec's `TypeError` first.
- **getPorts** lists the origin's grants whose device is plugged in (spec "available" ports), nothing else.
- **open/close.** `port.open` opens the device exclusively with the given options (all explicit; the polyfill applies spec defaults) behind the stream id `stream`: `stream.write` sends to the device, `stream.read` returns what it received, with the offset rules below. A resend of a successful open with the same `stream` succeeds again; any other second open of the same grant (the same origin in another tab or browser) is `InvalidStateError`. An unplugged device, an OS failure, or a device another origin or program holds open (`EBUSY`/`EWOULDBLOCK`) is `NetworkError`. `port.close` is idempotent; `stream.close` on a port's stream is `InvalidStateError`. Writes are accepted up to a 64 KiB window of bytes not yet in the kernel (`credit`); a device write failure is reported by the next write.
- **Gone.** A request naming a stream or port the app does not have open (closed by the idle sweep, closed because its browser quit, or lost when the app restarted) is `NetworkError`, so the page's streams end fatally and it can close and reopen, instead of retrying something that will never come back.
- **Device loss.** When a port's device is unplugged (IOKit removal) or its descriptor fails fatally, the app releases the descriptor and its exclusive hold at once. The stream stays until the page closes the port: reads return what arrived before the loss, then `NetworkError`; every other request on the port is `NetworkError`; `port.close` succeeds.
- **Revocation.** Revoking a grant (`ui.revoke`, `port.forget`, removing an insecure-origin exception, session end) closes its port before the revocation reports back; held requests on it fail with `NetworkError` and later ones find no port. Every request also re-checks its grant.
- **Receive errors** (`BreakError`, `FramingError`, `ParityError`, `BufferOverrunError`) are non-fatal and resend-safe. The app records each as a mark at the stream offset where it occurred, numbered from 1 per stream. A `stream.read` reply stops at the first mark the reader has not acknowledged and, once the reader's `offset` reaches it, carries it as `receiveError` with its `index`. The reader acknowledges marks with `errorsSeen` (the highest index it has delivered, default 0) on its next read; a lost reply is recovered by re-reading with the same `offset` and `errorsSeen`. Device loss is still a fatal `NetworkError` reply.
- **Flush and drain.** `port.flushInput` discards everything received and not yet read, including unacknowledged receive marks, and returns the read cursor and mark index to resume from. `port.flushOutput` discards everything written and not yet transmitted; `offset` is the end of everything the page ever queued, so bytes up to it that arrive later (a resend in flight) are duplicates and never reach the device. It returns the new write cursor. `port.drain` is held (like a read) until every byte before `offset` has been transmitted, answering `{drained: true}`, or `{drained: false}` when the hold expires; `offset` past the write cursor is `InvalidStateError`.
- **Hotplug** (`serial.watch`). Lists every grant of the origin, plugged in or not, with `connected` and an `epoch` that counts how many times the device came back after being seen absent (by this app run). The request is held until the list differs from `known` (the page's last answer) or the hold expires, so the page learns of connects and disconnects without polling and without seeing anything about devices it was not granted. An empty `known` with `waitMs: 0` fetches the baseline. Duplicate ports in `known` are `DataError`. The app cannot push, so this long-poll is the event path.

## Negotiation

On every new native port the background sends `hello` before anything else, carrying its ceiling `EXTENSION_MAX_CHUNK_BYTES`. The app replies with `min(extension ceiling, app ceiling)` and its maximum hold time `maxWaitMs`. Neither side ever puts more than `maxChunkBytes` of payload in a stream message. A worker restart re-negotiates on its new port.

Current values (ADR 0007, which records the measurements behind them): extension ceiling 16 MiB (half the largest native reply Safari was seen to deliver; larger replies are dropped silently), app ceiling 1 MiB (a latency budget), so hello negotiates 1 MiB; `maxWaitMs` 20 s. `MAX_DATA_BYTES`, the cap on any `data` field including `echo`, is 16 MiB on both sides.

## Streams

Both directions use absolute byte offsets, which make every resend idempotent even when it coalesces differently from the original.

- **Write** (`stream.write`): `data` holds the bytes starting at `offset`. The app accepts the part it has not seen (bytes before its write cursor are duplicates and are skipped), up to its free space, and replies with its new write cursor (`offset`) and remaining `credit` in bytes. A write that starts past the cursor is `InvalidStateError`. The sender keeps unacknowledged bytes and resends from the acknowledged offset.
- **Read** (`stream.read`): `offset` is the first byte the reader has not consumed; it acknowledges and releases everything before it. `maxBytes` is the reader's credit. The reply carries the bytes from `offset`, at most `min(maxBytes, maxChunkBytes)`, and stops early at an unacknowledged receive mark (above). A lost reply is recovered by re-reading from the same offset. A read behind an earlier acknowledgement (a stale, superseded pull) gets an empty reply.
- **Write with read**: a `stream.write` may carry a `read` (the `stream.read` fields minus `stream` and `waitMs`). The app does the write first, without holding it, and then the read, held for `waitMs`; the reply carries the read's result as `read`. If the write part fails the whole call fails as usual; if only the read part fails, the write's `offset`/`credit` still come back and the read's error is `readError`, so the sender never resends bytes the app already took. A command/response exchange (write a command, wait for its answer) then costs one message instead of two, which matters under the pacing below. The attached read is a read like any other: it releases an older held read and is released by a newer one.
- **Holds**: a read with no data, or a write with no credit (including an empty write, which asks for credit), is held until it can make progress or `min(waitMs, maxWaitMs)` elapses, then answered (empty data, or the unchanged cursor). A newer held request on the same stream and direction releases the older one. The background's per-attempt timeout adds `waitMs` to the base timeout, so a hold is never mistaken for a loss.
- **Adaptive chunking**: senders keep one request in flight per direction and coalesce everything queued meanwhile into the next message, up to `min(maxChunkBytes, credit)`. Under light load a message carries a few bytes and leaves at once; under heavy load messages grow toward the limit, and the message rate stays bounded by round trips and pacing rather than by the data rate.
- Idle streams (no request for 5 minutes) are closed by the app, closing their port. The polyfill sends an empty `stream.write` with `waitMs: 0` every 60 s on an otherwise idle open port. When Safari or Safari Technology Preview quits or crashes, the app closes the streams that browser's appex process used at once (ADR 0013).
- Quotas, enforced by the app per **site** (the origin's registrable domain under the Public Suffix List, so subdomains share; ADR 0013): 16 open serial ports per site and 64 in total; 4 loopback streams per site and 16 in total, counted apart so grant-less loopback streams can never take a serial port's slot; 128 requests in flight per site (held ones included). Over a quota is `InvalidStateError`.

## Reliability and pacing

- Background per-attempt timeout: 5 s, plus `waitMs` for held requests, plus 1 ms per 1000 base64 characters. Up to 3 attempts with backoff; then `NetworkError`. Error replies from the app are final and never retried.
- Every native send, including hello and resends, takes a token from a bucket of 30 refilled at 20/s, which keeps steady-state traffic within Safari's native-messaging budget (ADR 0006, re-measured in ADR 0013). Tokens are shared fairly between sites (start-time fair queuing, keyed by the same site as the app's quotas; the extension's own requests are one more key), so a busy site cannot delay another site's messages by more than one of its own (ADR 0013).
- The polyfill has a last-resort deadline of 10x the per-attempt timeout so no call can hang forever.
- The appex resends once over a fresh XPC connection after a connection error (app restart or launchd spawn); otherwise it replies `NetworkError`.

## Errors

`error.name` is one of the Web Serial `DOMException` names (`SecurityError`, `NotFoundError`, `InvalidStateError`, `NetworkError`, `NotSupportedError`, `NotAllowedError`, `AbortError`, `BufferOverrunError`, `BreakError`, `FramingError`, `ParityError`, `UnknownError`) or a bridge-level `DataError` (schema violation) / `TimeoutError` (polyfill deadline). The polyfill maps them to `DOMException`s 1:1, except that `DataError` and `TimeoutError` surface as `NetworkError`.

## Dev hooks

Built only with `WEBSERIAL_DEV=1` (`make install` passes it to both the extension and the app); release builds contain neither.

- Page: `window.__webserialDev` on every page the polyfill serves, with `call(type, body)` for raw bridge calls and the M1 measurement helpers.
- App: a pending request can be answered unattended for end-to-end tests, through the same `ui.chooser.open`/`select`/`cancel` path the popup uses. `defaults write io.burns.WebSerial WSDevChooserAutoSelect <value>` where `<value>` is a device path (`/dev/cu.usbserial-0001`), `first`, or `cancel`; `defaults write io.burns.WebSerial WSDevChooserRemember -bool true` makes the grant persistent. The popup still opens; the hook opens its own view (retrying if the popup replaces it) and selects after the input guard. `defaults delete io.burns.WebSerial WSDevChooserAutoSelect` turns it off. Any process running as the user can write these defaults, which is why the hook exists only in dev builds.

## Page-side model

The polyfill (`extension/src/polyfill/bridge-transport.ts`) keeps one read in flight per open port, prefetching up to `max(bufferSize, 64 KiB)` bytes ahead of the page, and coalesces page writes into one `stream.write` in flight, letting writes resolve while at most that many bytes wait. Each write that sends bytes carries the port's read (held 150 ms, so the next write is never kept waiting long); while it is in flight no plain `stream.read` is sent, and after it returns the next plain read waits 25 ms for another write to carry it. Replies from a plain read and a write's read can overlap (both start at the reader's offset); only bytes past what the page already holds are new. `readable.cancel()` maps to `port.flushInput`, `writable.abort()` to `port.flushOutput`, `writable.close()` to `port.drain`.
