# ADR 0012: Polyfill semantics, deviations from the spec, and WPT results

Status: accepted (2026-11-24)

## Context

M4 implements `navigator.serial` in the page (`extension/src/polyfill/serial.ts`). The behavior comes from the Web Serial spec (https://wicg.github.io/serial/, now https://serial.spec.whatwg.org/). Where the spec leaves room, the polyfill matches Chrome, as the Chromium `wpt_internal/serial` tests observe it. The page side reaches the app through the bridge (docs/protocol.md v5). Some spec behaviors cannot be reproduced from an extension, and some are refused for security reasons. This ADR lists the design choices and every known deviation, and records the WPT results.

## Design

- **Pluggable transport.** The core (`Serial`, `SerialPort`, streams, events) talks to a `SerialTransport` (`polyfill/transport.ts`):
  - Production uses `BridgeTransport`, over the content-script MessageChannel.
  - Tests and the WPT harness use `FakeSerialService` (`src/testing/fake-serial.ts`), which also implements the device-side API of Chromium's `fake-serial.js`, the one `automation.js` drives.
  - Both run the same core code.
- **Interface objects follow WebIDL**:
  - Constructors throw `TypeError` and have `length` 0.
  - Operations and attributes are enumerable and brand-checked; each prototype has a `Symbol.toStringTag`.
  - Optional-argument operations have `length` 0.
  - Dictionary members are converted in lexicographic order, with `[EnforceRange]` where the IDL says so.
  - `Serial`/`SerialPort` are writable, non-enumerable globals; `Navigator.prototype.serial` is an enumerable getter.
- **Event path.** A SerialPort's events capture through, and bubble to, `navigator.serial` (spec "get the parent"). Native `EventTarget` has no parent hook, so both classes run DOM's dispatch algorithm themselves (`polyfill/events.ts`):
  - It handles capture and bubble phases, `stopPropagation` and `stopImmediatePropagation`, `cancelBubble`, `once`, `passive` and `signal`.
  - It also provides the `on*` handler attributes.
  - At the target, capturing listeners run first, as DOM now specifies. Chrome fails that ordering test (its `-expected.txt`); the polyfill passes it.
- **Readable stream.** It is a byte stream (`type: "bytes"`) with `highWaterMark = bufferSize`.
  - Each pull reads up to `desiredSize`, or the BYOB view's length.
  - `cancel()` discards buffered input (`port.flushInput`).
  - A receive error (`BreakError`, `FramingError`, `ParityError`, `BufferOverrunError`) or an OS error (`UnknownError`) errors the stream at the position it occurred. The next `port.readable` continues after it.
  - `NetworkError` is fatal: the port's `readable` stays `null` until it is closed.
- **Writable stream.** It uses a byte-counting strategy (`highWaterMark = bufferSize`).
  - `close()` drains (`port.drain`); `abort()` discards pending output (`port.flushOutput`).
  - A chunk is copied a `bufferSize` slice at a time, like Chrome's data pipe. If the page detaches the buffer mid-write, the write ends early and succeeds (Chrome's test).
  - Write errors end the stream. `NetworkError` is fatal; any other error yields a fresh `writable`.
- **close().** If either stream is locked, `close()` rejects `TypeError` and changes nothing (Chrome). Otherwise it cancels the readable, aborts the writable with an `InvalidStateError` reason, and waits for both before closing the device.
- **forget().**
  - Revokes the grant natively and errors both streams with `NetworkError`.
  - The port can never reopen: `open()` rejects `NetworkError` (Chrome).
  - Its late connect/disconnect events are dropped.
- **Events from a long-poll.** The app cannot push to the page (ADR 0006), so `connect`/`disconnect` come from `serial.watch`. This is a held request listing only the origin's own grants, each with a per-device epoch.
  - Watching starts when the page shows interest: `getPorts()`, `requestPort()`, an `onconnect`/`ondisconnect` handler, or a `connect`/`disconnect` listener on `navigator.serial` or a port. A page that never asks costs nothing.
  - New grants are not events (Chrome fires none for `requestPort`).
  - If a device is unplugged and replugged between two answers, its epoch changes, and the polyfill fires `disconnect` then `connect`.
- **Throughput.** Reads are prefetched into a page-side buffer of `max(bufferSize, 64 KiB)`, and writes are coalesced and may resolve once queued (up to the same amount). Flow control stays credit-based end to end. Messages are still bounded by ADR 0006's ~10/s native budget, so small request/response protocols (esptool's command exchanges) are bounded by message rate, not bandwidth. Two protocol v5 changes keep an exchange at one message:
  - Each write that sends bytes carries the port's read (docs/protocol.md, "Write with read"), so the device's answer comes back on the write's reply.
  - The app gathers a device reply that arrives in several USB packets (5 ms quiet gap, 25 ms at most) instead of answering with the first packet.

  Before these changes an esptool command cost two to three messages, ~300 ms, which missed its 200 ms timeouts about one run in two.
- **Error names** reach the page as `DOMException`s of the same name. The bridge-level `DataError`/`TimeoutError` become `NetworkError`, and any failure in `open()` becomes `NetworkError` (spec).
- **Ports outlive nothing.** When the page that opened a port goes away (navigation, reload, closed tab), its ports close at once (Chrome semantics). The content script closes them on `pagehide`, because Safari may keep the page in the back/forward cache with the content script's connection still up. The background also closes them when that connection drops. An idle open port sends a keepalive every 60 s, so the app's 5-minute idle sweep only catches ports whose page vanished without the background noticing (a worker restart).

## Deviations

| Behavior | Spec / Chrome | Here | Why |
| --- | --- | --- | --- |
| Workers | `Serial` exposed in dedicated workers | Window only | Content scripts cannot run in workers. |
| Opaque origins (sandboxed iframes without `allow-same-origin`, `data:`) | Available with `allow="serial"`; grants keyed to the opaque origin | No `navigator.serial` | An opaque origin has no stable identity for the app to key grants to. The fix that found this: `location.origin` reports the URL's origin inside a sandboxed frame, so the check uses `self.origin`. |
| `about:blank`/`srcdoc` frames | Inherit the parent's API | No `navigator.serial` | The extension does not inject into them (no `match_about_blank`). Same-origin frames can use `parent.navigator.serial`. |
| Cross-origin iframes | Allowed when delegated with `allow="serial"` | Refused (`SecurityError`) | The background cannot see the `allow` attribute (ADR 0009). |
| Permissions Policy header (`Permissions-Policy: serial=()`) | Disables the API | Ignored | Neither the page nor the extension can read a document's effective policy in Safari (no `document.featurePolicy`, no header access). |
| Insecure contexts (plain-HTTP pages) | `[SecureContext]`: no `navigator.serial` | Exposed like on secure pages; the chooser carries a warning and a grant is the only consent | User decision (ADR 0015): allowing an insecure site is the same decision as granting it a device. Loopback origins count as secure. |
| Events' `isTrusted` | `true` | `false` | Script-dispatched. |
| Bluetooth RFCOMM ports | Supported | Never offered. Filters naming only Bluetooth service classes: `requestPort()` rejects `NotFoundError`. Assigned-number names are not resolved, so only UUIDs and 16/32-bit aliases are valid. | No Bluetooth serial support in the app. |
| `bufferSize` | Implementation-defined maximum | 16 MiB (Chrome's limit) | |
| Back/forward cache | A page with an open port is not cached | Its ports close on `pagehide`; a page restored from the cache finds their streams errored and recovers with `close()` then `open()` | An extension cannot make a page ineligible for Safari's cache. |

## WPT

Vendored at pinned commits by `third_party/wpt/sync.sh` (commits in `third_party/wpt/COMMITS`): upstream `serial/` plus its shared resources, and Chromium's `wpt_internal/serial` behavioral suite. Two runners, both against the same polyfill core and the in-page fake:

- **Node** (`extension/tests/wpt.test.ts`, part of `make test`). It runs the Chromium `.any.js` files and `serial_requestPort.https.window.js` with the real `testharness.js` in a `vm` context. The only stand-in is `trustedClick()`, which grants transient activation. Result: 26/26 files pass. One expected failure is allowlisted in the test file.
- **Safari** (`test-harness/server.mjs`, run with `node test-harness/server.mjs`, then open `http://localhost:8765/`):
  - It serves the files the way wptserve would, generating wrappers and META scripts.
  - It injects `test-harness/dist/wpt-shim.js` into every page, the way the extension injects its polyfill at `document_start`. Build the shim first with `npm run build:testing` in `extension/`.
  - The automatic tests run in a frame. Keep the tab in front: Safari stalls timers in background tabs and off-screen frames, and the fake's task hops depend on them.

Safari 27.0.1, macOS 27.0.1, automatic run (36 files, 161 subtests): **130 pass, 28 fail, 2 time out, 1 not run.**
- `idlharness` passes 57/57.
- Every Chromium behavioral file (`serialPort_*`, `serial_getPorts`, `serial_onconnect`, `serial_ondisconnect`) passes in full.
- Every failure, timeout and not-run is in the list below.

Tests that cannot pass here, and why:

- **Chromium/Mojo-only.** `serial_getPorts-mojoServiceUnavailable`, `serial_requestPort-mojoServiceUnavailable` and `serialPort_detachedFrame` drive Mojo interface interceptors.
- **Needs `GCController`.** `serialPort_readable_gc` uses Chromium's test-only GC hook.
- **`about:blank` frame.** `serial_detachedFrame` reads `navigator.serial` from an `about:blank` iframe (see Deviations). The detached-context behavior itself (`NotSupportedError`) is implemented.
- **Permissions Policy.** The `serial/*permissions-policy*.sub.html` files need wptserve subdomains and the `/permissions-policy/` resources, which are not vendored. Their header-based assertions would fail anyway (see Deviations), as does `serial_disabled_by_permissions_policy_event_not_fired`.
- **Sandboxed iframes.** `serial/getPorts/sandboxed_iframe` and `serial/requestPort/sandboxed_iframe` fail by design (opaque origins, see Deviations): the getPorts one times out waiting for a `navigator.serial` that never appears.
- **Workers.** The `.any.js` worker variants are not generated (no worker support).
- **Need a trusted click.** `serial_requestPort.https.window.js` and `requestPort/sandboxed_iframe` need a real click.
  - On macOS 27, synthetic CGEvent clicks (`safari_native_click`, System Events) do not reach web content, and safaridriver needs "Allow remote automation" turned on.
  - The requestPort file runs in Node instead (10/10).
  - In Safari, the transient-activation path was verified with a keyboard activation (System Events keystroke), through the real extension and popup.

## Hardware

esptool-js 0.7.1 (`test-harness/esptool.html`, a dev dependency of `test-harness/`, never shipped) against an ESP32-D0WD-V3 on a CP2102 (`/dev/cu.usbserial-0001`), real extension (notarized dev build), real popup chooser:

- DTR/RTS reset into the ROM bootloader (`default_reset`), sync, chip detection, stub upload. Then the port is closed and reopened at 921600.
- MicroPython 1.29.0 (1,790,544 bytes, 1,172,437 compressed) written at 0x1000 after a full chip erase. The flash MD5 was verified against the image ("Hash of data verified").
- 5 consecutive runs passed, each reloading the page and reopening the port: sync in ~5 s, erase+flash+verify in 43.0-43.4 s, boot banner `MicroPython v1.29.0 on 2026-08-24; Generic ESP32 module with ESP32`.
- Reset to the application at 115200: the boot log (ROM banner, MicroPython banner) is read back through `port.readable`, and Ctrl-B is written through `port.writable`.

Flashing is message-rate bound, not baud bound. esptool waits for an acknowledgement per 16 KiB block and each block needs a few bridge messages against ADR 0006's ~10/s budget, so writing runs at ~40 KB/s, about half of what 921600 baud allows. Chip detection (dozens of register reads, one message each) takes ~5 s for the same reason.

Two hardware findings fixed on the way:
- The CP210x driver refuses about 1 in 500 `tcsetattr` calls with `EINVAL` right after a session at a custom speed (reproduced with plain termios calls, no app involved). It succeeds ~10 ms later, so SerialCore retries.
- Before ports closed with their page, a reload found the port still open (`InvalidStateError`) until the app's idle sweep.

## Consequences

- The fake and the WPT shim are test tooling. `extension/esbuild.mjs` never bundles `src/testing/`, and the shim is built to `test-harness/dist/` (gitignored).
- `make test` runs the Chromium suite under Node. A behavior change that breaks a Chromium test fails CI.
- Re-syncing WPT is `third_party/wpt/sync.sh <wpt-commit> <chromium-commit>`. Local patches would go in `third_party/wpt/patches/`; there are none.
