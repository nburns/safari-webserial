# Architecture

```
┌─ Safari ────────────────────────────────┐    ┌─ WebSerial agent (launchd, no UI) ───────────┐
│  page world: serial-polyfill.js         │    │  Chooser sessions (origin-scoped, TTL)       │
│    ↕ postMessage, nonce-keyed channel   │    │  Grants store (per-origin, revocable)        │
│  content script (isolated world)        │    │  SerialCore: IOKit enumeration,              │
│    ↕ browser.runtime Port               │    │    POSIX/termios I/O, DispatchSourceRead     │
│  background service worker ◄─ popup     │    └──────────────────▲───────────────────────────┘
│    ↕ connectNative Port (JSON+base64)   │                       │ XPC (app-group Mach service,
│  appex: SafariWebExtensionHandler ──────┼───────────────────────┘      same JSON, opaque relay)
│  (sandboxed, thin relay only)           │
└─────────────────────────────────────────┘
```

## Components

- **Polyfill** (`extension/src/polyfill`): full `navigator.serial` implementation in the page world over a pluggable transport. Production transport speaks to the content script; the test transport is an in-page fake that lets the WPT `serial/` suite run unmodified, under Node (`make test`) and in Safari through `test-harness/` (ADR 0012).
- **Content script** (`extension/src/content`): runs at `document_start` in the isolated world alongside the MAIN-world polyfill, hands it a private `MessagePort` in a per-navigation nonce-tagged handshake, and relays its calls to a `browser.runtime` port (`docs/protocol.md`, "Page channel").
- **Background** (`extension/src/background`): MV3 service worker; stateless relay that opens the `connectNative` port on demand and reopens it after the worker is torn down (ADR 0005); attaches browser-asserted origin metadata to every request. It serves the `ui.*` port only to this extension's `popup.html`, opens the popup when a tab requests a port, and badges that tab (ADR 0011).
- **Popup** (`extension/src/popup`, `extension/public/popup.html`): the toolbar popup. A UI-free controller (vitest-tested) drives a thin DOM shell styled with WebKit system colors and fonts. It shows the chooser for the current tab's pending request, otherwise the site-access list (revoke) (ADR 0011). A plain-HTTP origin's chooser carries a warning banner; granting under it is the consent (ADR 0015).
- **Appex** (`app/Extension`): `SafariWebExtensionHandler`, a thin relay that forwards each native message's JSON unchanged to the main app's XPC service and returns the reply. No serial I/O, no state, no protocol logic (ADR 0001).
- **Main app** (`app/WebSerial`): faceless launchd agent (`SMAppService`) that vends the app-group Mach service, so launchd starts it on demand (ADR 0003). It has no windows, Dock icon or menu; a Finder launch registers the agent and shows one alert pointing to the toolbar button (ADR 0010, ADR 0011). It hosts the XPC listener (code-signature-validated, ADR 0004). Protocol validation, the grant store, chooser sessions and port serving live in the UI-free `Bridge` module of the SerialCore package (ADR 0009, ADR 0011).
- **SerialCore** (`app/SerialCore`): SPM package; IOKit enumeration, hotplug and device identity, termios I/O with exclusive access, in-band receive errors and bounded buffering (ADR 0008), tested against `socat` PTY pairs without Safari and against real adapters with `scripts/hardware-test.sh`.

## Flow examples

- `requestPort()`: page (user gesture, checked by the content script) → content → background (origin attached, frame and secure-context rules) → appex → XPC → app creates a chooser session while the request is held and re-polled; the background opens the popup, which opens a view of the session (filtered device list, opaque ids) and polls it → the user picks a device → `ui.chooser.select`, checked natively against the session, the offered list and the input guard → grant recorded → random port handle and USB IDs flow back.
- Data read: the polyfill pulls with `stream.read` (its credit in bytes, plus the offset it has consumed); the app holds the request until `DispatchSourceRead` data is buffered, then replies with everything buffered up to `min(credit, maxChunkBytes)` as base64 back through appex → background → content → polyfill `ReadableStream`. Nothing is pushed (ADR 0005, ADR 0006). A write that sends bytes carries the port's read, so a command and its answer cost one message (protocol v5, ADR 0012).

See `docs/decisions/` for why, and `docs/protocol.md` for the bridge protocol.
