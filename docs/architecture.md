# Architecture

```
┌─ Safari ────────────────────────────────┐    ┌─ WebSerial.app (Developer ID, un-sandboxed) ─┐
│  page world: serial-polyfill.js         │    │  Chooser window (shows origin, device list)  │
│    ↕ postMessage, nonce-keyed channel   │    │  Grants store (per-origin, revocable)        │
│  content script (isolated world)        │    │  SerialCore: IOKit enumeration,              │
│    ↕ browser.runtime Port               │    │    POSIX/termios I/O, DispatchSourceRead     │
│  background service worker              │    └──────────────────▲───────────────────────────┘
│    ↕ connectNative Port (JSON+base64)   │                       │ XPC (app-group Mach service,
│  appex: SafariWebExtensionHandler ──────┼───────────────────────┘      same JSON, opaque relay)
│  (sandboxed, thin relay only)           │
└─────────────────────────────────────────┘
```

## Components

- **Polyfill** (`extension/src/polyfill`): full `navigator.serial` implementation in the page world over a pluggable transport. Production transport speaks to the content script; the test transport is an in-page fake that lets the WPT `serial/` suite run unmodified.
- **Content script** (`extension/src/content`): runs at `document_start` in the isolated world alongside the MAIN-world polyfill, hands it a private `MessagePort` in a per-navigation nonce-tagged handshake, and relays its calls to a `browser.runtime` port (`docs/protocol.md`, "Page channel").
- **Background** (`extension/src/background`): MV3 service worker; stateless relay that opens the `connectNative` port on demand and reopens it after the worker is torn down (ADR 0005); attaches browser-asserted origin metadata to every request.
- **Appex** (`app/Extension`): `SafariWebExtensionHandler`, a thin relay that forwards each native message's JSON unchanged to the main app's XPC service and returns the reply. No serial I/O, no state, no protocol logic (ADR 0001).
- **Main app** (`app/WebSerial`): accessory app (no Dock icon) registered as a launchd agent (`SMAppService`) that vends the app-group Mach service, so launchd starts it on demand (ADR 0003); a Finder launch hands off to the agent (ADR 0010). It hosts the XPC listener (code-signature-validated, ADR 0004), the chooser panel and the management window. Protocol validation, the grant store, the chooser's logic and port serving live in the UI-free `Bridge` module of the SerialCore package (ADR 0009); the app supplies only windows.
- **SerialCore** (`app/SerialCore`): SPM package; IOKit enumeration, hotplug and device identity, termios I/O with exclusive access, in-band receive errors and bounded buffering (ADR 0008), tested against `socat` PTY pairs without Safari and against real adapters with `scripts/hardware-test.sh`.

## Flow examples

- `requestPort()`: page (user gesture, checked by the content script) → content → background (origin attached, frame and secure-context rules) → appex → XPC → app shows the native chooser, filtered natively, while the request is held and re-polled → grant recorded → random port handle and USB IDs flow back.
- Data read: the polyfill pulls with `stream.read` (its credit in bytes, plus the offset it has consumed); the app holds the request until `DispatchSourceRead` data is buffered, then replies with everything buffered up to `min(credit, maxChunkBytes)` as base64 back through appex → background → content → polyfill `ReadableStream`. Nothing is pushed (ADR 0005, ADR 0006).

See `docs/decisions/` for why, and `docs/protocol.md` for the bridge protocol.
