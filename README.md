# WebSerial for Safari

The [Web Serial API](https://wicg.github.io/serial/) for Safari on macOS: an open-source Safari Web Extension plus native host app that lets sites like [ESP Web Tools](https://esphome.github.io/esp-web-tools/), [web.esphome.io](https://web.esphome.io), and esptool-js talk to serial devices from Safari.

Safari does not implement Web Serial and WebKit's position is opposed. This project bridges the gap with a full-spec `navigator.serial` polyfill injected by a Safari Web Extension, backed by a faceless native macOS agent that owns the hardware and the per-origin grant store and enforces every permission decision. The chooser and site settings live in the extension's toolbar popup.

**Status: pre-alpha.** Project scaffold; nothing usable yet. See `todos/` for the roadmap.

## How it works

```
┌─ Safari ────────────────────────────────┐    ┌─ WebSerial agent (launchd, no UI) ───────────┐
│  page world: serial-polyfill.js         │    │  Chooser sessions (origin-scoped, TTL)       │
│    ↕ postMessage, nonce-keyed channel   │    │  Grants store (per-origin, revocable)        │
│  content script (isolated world)        │    │  SerialCore: IOKit enumeration,              │
│    ↕ browser.runtime Port               │    │    POSIX/termios I/O                         │
│  background service worker ◄─ popup     │    └──────────────────▲───────────────────────────┘
│    ↕ connectNative Port (JSON+base64)   │                       │ XPC (app-group Mach service)
│  appex: SafariWebExtensionHandler ──────┼───────────────────────┘
│  (sandboxed, thin relay only)           │
└─────────────────────────────────────────┘
```

Serial I/O lives in the main app, not the sandboxed app extension; the extension handler is a thin relay. The toolbar popup draws the chooser and the site-access settings; the agent decides what it may show and what a selection may grant (ADR 0011). Rationale and alternatives are recorded in `docs/decisions/`.

## Security model

Priorities, in order: secure/privacy-preserving, robust, fast.

- Pages can never enumerate devices. `requestPort()` opens the toolbar popup's chooser, whose device list the agent serves only for that pending request and origin; `getPorts()` returns only ports previously granted to that origin.
- Origins come from browser-asserted extension metadata, never from page-supplied data.
- Grants are per-origin and per-device (USB VID/PID/serial number), for the Safari session by default or remembered if the user chooses, and revocable from the toolbar popup; revoking closes any open connection at once. Pages hold random per-grant port handles and learn only USB vendor/product IDs.
- Cross-origin frames are refused (Web Serial's permissions policy defaults to `'self'`), and `requestPort()` requires a user gesture, checked outside the page.
- Plain-HTTP sites (e.g. a LAN Home Assistant) can use the API too, unlike the spec's secure-contexts rule: their chooser warns that anyone who can tamper with the site's traffic could use the device, and granting under that warning is the only consent (ADR 0015).
- Zero network code. No telemetry, no phone-home.

## Building

Requires Xcode 16+, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), Node 20+, and `socat` for the SerialCore PTY tests (`brew install socat`).

```sh
make build        # build extension JS, generate the Xcode project, build the app
make test         # extension unit tests + SerialCore tests
make build-unsigned  # CI-style build without code signing
```

To run in Safari: set your team ID and a Developer ID identity in `app/Config/Local.xcconfig` (copy the `.template`), store notarization credentials with `xcrun notarytool store-credentials`, then run `make install` (`NOTARY_PROFILE=<profile>` if yours differs from the Makefile default). It builds a Release app, notarizes and staples it, re-registers the appex with `pluginkit`, and relaunches Safari. Launch WebSerial.app once so it registers its launchd agent, then enable the extension in Safari → Settings → Extensions. WebSerial has no window, Dock icon or menu: sites ask for a port through the WebSerial toolbar button's popup, which also lists and revokes site access. Opening the app again only explains this. Every build Safari loads is notarized; the project does not use Safari's "Allow Unsigned Extensions". `WEBSERIAL_DEV=1 make install` builds the extension with `window.__webserialDev` hooks for driving the bridge from a page.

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
