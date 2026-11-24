# Architecture

```
┌─ Safari ────────────────────────────────┐    ┌─ WebSerial.app (Developer ID, un-sandboxed) ─┐
│  page world: serial-polyfill.js         │    │  Chooser window (shows origin, device list)  │
│    ↕ postMessage, nonce-keyed channel   │    │  Grants store (per-origin, revocable)        │
│  content script (isolated world)        │    │  SerialCore: IOKit enumeration,              │
│    ↕ browser.runtime Port               │    │    POSIX/termios I/O, DispatchSourceRead     │
│  background service worker              │    └──────────────────▲───────────────────────────┘
│    ↕ connectNative Port (JSON+base64)   │                       │ XPC (app-group Mach service,
│  appex: SafariWebExtensionHandler ──────┼───────────────────────┘      binary-clean, typed)
│  (sandboxed, thin relay only)           │
└─────────────────────────────────────────┘
```

## Components

- **Polyfill** (`extension/src/polyfill`): full `navigator.serial` implementation in the page world over a pluggable transport. Production transport speaks to the content script; the test transport is an in-page fake that lets the WPT `serial/` suite run unmodified.
- **Content script** (`extension/src/content`): injects the polyfill at `document_start`, relays messages over a nonce-keyed `postMessage` channel to a `browser.runtime` port.
- **Background** (`extension/src/background`): MV3 service worker; stateless relay that opens the `connectNative` port on demand and reopens it after the worker is torn down (ADR 0005); attaches browser-asserted origin metadata to every request.
- **Appex** (`app/Extension`): `SafariWebExtensionHandler`, a thin relay to the main app's XPC service. No serial I/O, no state (ADR 0001).
- **Main app** (`app/WebSerial`): chooser UI, grant store, XPC listener (code-signature-validated, ADR 0004), port ownership and arbitration. Registered as a launchd agent (`SMAppService`) that vends the app-group Mach service, so launchd starts it on demand (ADR 0003).
- **SerialCore** (`app/SerialCore`): SPM package; IOKit enumeration and termios I/O, tested against `socat` PTY pairs without Safari.

## Flow examples

- `requestPort()`: page → content → background (origin attached) → appex → XPC → app shows native chooser → grant recorded → port descriptor flows back.
- Data read: app `DispatchSourceRead` → XPC → appex → base64 chunk over native port → background → content → polyfill `ReadableStream` (credit-based flow control keeps backpressure real end-to-end).

See `docs/decisions/` for why, and `docs/protocol.md` for the bridge protocol.
