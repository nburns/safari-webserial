# WebSerial for Safari

The [Web Serial API](https://wicg.github.io/serial/) for Safari on macOS: an open-source Safari Web Extension plus native host app that lets sites like [ESP Web Tools](https://esphome.github.io/esp-web-tools/), [web.esphome.io](https://web.esphome.io), and esptool-js talk to serial devices from Safari.

Safari does not implement Web Serial and WebKit's position is opposed. This project bridges the gap with a full-spec `navigator.serial` polyfill injected by a Safari Web Extension, backed by a native macOS app that owns the hardware, the permission prompts, and the per-origin grant store.

**Status: pre-alpha.** Project scaffold; nothing usable yet. See `todos/` for the roadmap.

## How it works

```
┌─ Safari ────────────────────────────────┐    ┌─ WebSerial.app (Developer ID, un-sandboxed) ─┐
│  page world: serial-polyfill.js         │    │  Chooser window (shows origin, device list)  │
│    ↕ postMessage, nonce-keyed channel   │    │  Grants store (per-origin, revocable)        │
│  content script (isolated world)        │    │  SerialCore: IOKit enumeration,              │
│    ↕ browser.runtime Port               │    │    POSIX/termios I/O                         │
│  background service worker              │    └──────────────────▲───────────────────────────┘
│    ↕ connectNative Port (JSON+base64)   │                       │ XPC (app-group Mach service)
│  appex: SafariWebExtensionHandler ──────┼───────────────────────┘
│  (sandboxed, thin relay only)           │
└─────────────────────────────────────────┘
```

Serial I/O lives in the main app, not the sandboxed app extension; the extension handler is a thin relay. Rationale and alternatives are recorded in `docs/decisions/`.

## Security model

Priorities, in order: secure/privacy-preserving, robust, fast.

- Pages can never enumerate devices. `requestPort()` opens a native chooser window; `getPorts()` returns only ports previously granted to that origin.
- Origins come from browser-asserted extension metadata, never from page-supplied data.
- Grants are per-origin and per-device (USB VID/PID/serial number), for the Safari session by default or remembered if the user chooses, and revocable in the app; revoking closes any open connection at once. Pages hold random per-grant port handles and learn only USB vendor/product IDs.
- Cross-origin frames are refused (Web Serial's permissions policy defaults to `'self'`), and `requestPort()` requires a user gesture, checked outside the page.
- Secure contexts only by default (matching the spec); explicit per-origin exceptions for plain-HTTP origins (e.g. a LAN Home Assistant) can be granted in the app.
- Zero network code. No telemetry, no phone-home.

## Building

Requires Xcode 16+, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), Node 20+, and `socat` for the SerialCore PTY tests (`brew install socat`).

```sh
make build        # build extension JS, generate the Xcode project, build the app
make test         # extension unit tests + SerialCore tests
make build-unsigned  # CI-style build without code signing
```

To run in Safari: set your team ID and a Developer ID identity in `app/Config/Local.xcconfig` (copy the `.template`), store notarization credentials with `xcrun notarytool store-credentials`, then run `make install` (`NOTARY_PROFILE=<profile>` if yours differs from the Makefile default). It builds a Release app, notarizes and staples it, re-registers the appex with `pluginkit`, and relaunches Safari. Launch WebSerial.app once so it registers its launchd agent, then enable the extension in Safari → Settings → Extensions. WebSerial has no Dock icon: it appears only to ask which port a site may use, and opening the app shows its permissions window. Every build Safari loads is notarized; the project does not use Safari's "Allow Unsigned Extensions". `WEBSERIAL_DEV=1 make install` builds the extension with `window.__webserialDev` hooks for driving the bridge from a page.

## Layout

```
extension/        TypeScript: polyfill, content script, background, bridge protocol
app/              XcodeGen project: WebSerial app + Safari web extension appex
app/SerialCore/   SPM package: device enumeration and serial I/O (testable without Safari)
docs/             Architecture, bridge protocol, ADRs
todos/            Milestone checklists
```

## License

MIT — see [LICENSE](LICENSE).
