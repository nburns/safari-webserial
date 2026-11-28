<p align="center">
  <img src="assets/icons/app-icon.svg" alt="WebSerial for Safari" width="128" height="128">
</p>

# WebSerial for Safari

The [Web Serial API](https://wicg.github.io/serial/) for Safari on macOS: an open-source Safari Web Extension plus native host app that lets sites like [ESP Web Tools](https://esphome.github.io/esp-web-tools/), [web.esphome.io](https://web.esphome.io), and esptool-js talk to serial devices from Safari.

Safari does not implement Web Serial and WebKit's position is opposed. This project bridges the gap with a full-spec `navigator.serial` polyfill injected by a Safari Web Extension, backed by a faceless native macOS agent that owns the hardware and the per-origin grant store and enforces every permission decision. The chooser and site settings live in the extension's toolbar popup.

**Status: 1.0.0.** Works with ESP Web Tools, web.esphome.io, esptool-js and MicroPython REPLs on macOS 14 and later. See `todos/` for the roadmap.

## Install

1. Download `WebSerial-<version>.dmg` from the releases page.
   - It is signed with Developer ID, notarized and stapled.
   - Optional: compare its SHA-256 with the `.sha256` file next to it, using `shasum -a 256 WebSerial-<version>.dmg`.
2. Open the disk image and drag **WebSerial** into **Applications**.
3. Open WebSerial from Applications once.
   - It registers its background service and shows one alert. WebSerial has no window, Dock icon or menu.
   - The alert's **Open Safari Extensions Settings** button takes you to the next step.
4. In Safari, choose **Settings → Extensions** and turn on **WebSerial for Safari**.
5. Visit a site that uses Web Serial (for example [web.esphome.io](https://web.esphome.io)). Click the WebSerial button in the toolbar and choose **Always Allow on This Website**. The extension only runs on sites you allow, so `navigator.serial` is missing everywhere else.
6. Click the site's own **Connect** button.
   - Safari opens the WebSerial popup with the chooser. Pick the device.
   - The chooser offers access for this Safari session or remembered. Remembered access survives restarts; session access ends when Safari quits.
   - The same popup lists every site's access, and revokes it, at any time.

Plain-HTTP sites (for example a Home Assistant on your LAN at `http://homeassistant.local:8123`) work too.
- Their chooser warns that anyone who can tamper with the site's traffic could use the device.
- Granting under that warning is the consent; there is no separate exception list (ADR 0015).

To uninstall:
1. Turn the extension off in Safari's settings.
2. Quit Safari.
3. Delete WebSerial from Applications.
4. Optionally remove remembered grants: `~/Library/Group Containers/<team>.io.burns.webserial/`.

## Troubleshooting

**WebSerial is not listed in Safari → Settings → Extensions.**
- Open WebSerial from Applications once, then quit and reopen Safari.
- Safari only lists extensions whose app is intact and accepted by Gatekeeper. These commands should report `accepted` / `source=Notarized Developer ID` and one registration whose path is in `/Applications`:

  ```sh
  spctl --assess -vv --type execute /Applications/WebSerial.app
  pluginkit -m -v -i io.burns.WebSerialExtension
  ```

- If pluginkit lists an old copy (another disk image, a build folder, the Trash), delete that copy and run `pluginkit -a /Applications/WebSerial.app/Contents/PlugIns/WebSerialExtension.appex`.
- Do not use Safari's "Allow Unsigned Extensions": release builds never need it.

**The site says Web Serial is not supported, or `navigator.serial` is undefined.**
- The extension is not allowed on that site. Click the WebSerial toolbar button, or open **Settings → Extensions → WebSerial for Safari → Edit Websites**, and allow the site.
- Reload the page afterwards: the extension injects `navigator.serial` when the page starts loading.

**Connect does nothing, or the chooser is empty.**
- The chooser lives in the toolbar popup. If the toolbar is hidden or WebSerial was removed from it, add it back with **View → Customize Toolbar**.
- The device list shows serial devices macOS sees. Check that the device appears as `/dev/cu.*` in Terminal (`ls /dev/cu.*`); some USB-serial chips need a vendor driver.
- Cross-origin iframes cannot use the API (the spec's `'self'` default). The page must call `requestPort()` from a click or key press.

**"Access denied" or a port that is already open.**
- The device is open in another browser, another tab, or a program such as a serial monitor, `screen` or the Arduino IDE. Only one holder at a time; close the other one.

**A site that used to work no longer sees its device.**
- Session grants end when Safari quits; choose the device again, or choose "remember" in the chooser.
- Grants are per device (USB vendor, product and serial number). A board that re-enumerates with a different product ID, like an Arduino bootloader, needs its own grant.
- The popup's site list shows and revokes every grant.

**The first request after a while takes a few seconds.**
- The background service is started by macOS on demand. It exits about a minute after Safari quits, when nothing needs it (ADR 0014).
- The first request afterwards starts it again, normally in well under a second. If it was stopped very recently, launchd can hold the restart for up to 10 seconds.
- If WebSerial was turned off in **System Settings → General → Login Items & Extensions**, nothing can start it. Opening the app shows an alert that says so.

**After updating or moving WebSerial, a site behaves like the old version.**
- Open WebSerial once from Applications. That re-registers the background service from the new copy.
- Then quit Safari completely and reopen it. Safari keeps the extension's scripts it loaded at launch.
- Delete any other copy of WebSerial.app (a disk image, Downloads), so Safari cannot load the extension from it.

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

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full setup, test matrix and release process. In short, building requires Xcode 16+, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), Node 20+, and `socat` for the SerialCore PTY tests (`brew install socat`).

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
