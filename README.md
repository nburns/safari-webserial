<p align="center">
  <img src="assets/icons/toolbar.svg" alt="WebSerial for Safari" width="128" height="128">
</p>

# WebSerial for Safari

The [Web Serial API](https://wicg.github.io/serial/) for Safari on macOS: a Safari Web Extension plus a native host app that lets sites like [ESP Web Tools](https://esphome.github.io/esp-web-tools/), [web.esphome.io](https://web.esphome.io), and esptool-js talk to serial devices from Safari.

Safari does not implement Web Serial, so the extension injects a full-spec `navigator.serial` polyfill into pages. A faceless native agent owns the hardware, the per-origin grants, and every permission decision; the device chooser and site settings live in the extension's toolbar popup.

Works with ESP Web Tools, web.esphome.io, esptool-js and MicroPython REPLs on macOS 14 and later.

## Install

1. Download `WebSerial-<version>.dmg` from the releases page. It is signed and notarized; a `.sha256` file is published next to it if you want to verify the download.
2. Drag **WebSerial** into **Applications** and open it once. It has no window, Dock icon or menu — it registers its background service and shows a single alert whose button takes you to the next step.
3. In Safari, turn on **WebSerial for Safari** under **Settings → Extensions**.
4. On a site that uses Web Serial (for example [web.esphome.io](https://web.esphome.io)), click the WebSerial toolbar button and choose **Always Allow on This Website**. The extension only runs on sites you allow; `navigator.serial` doesn't exist anywhere else.
5. Click the site's own **Connect** button and pick your device in the chooser. Access lasts for the Safari session, or across restarts if you choose to remember it. The same popup lists every site's access and revokes it at any time.

Plain-HTTP sites (a Home Assistant on your LAN, say) work too; their chooser warns that anyone who can tamper with the site's traffic could use the device.

To uninstall: turn the extension off in Safari, quit Safari, and delete WebSerial from Applications. Remembered grants live in `~/Library/Group Containers/<team>.io.burns.webserial/` if you want those gone too.

Something not working? See [docs/troubleshooting.md](docs/troubleshooting.md).

## How it works

```mermaid
flowchart TB
    subgraph safari["Safari"]
        page["serial-polyfill.js<br><i>page world</i>"]
        content["content script<br><i>isolated world</i>"]
        background["background<br>service worker"]
        popup["toolbar popup<br>chooser · site settings"]
        appex["appex<br><i>sandboxed thin relay</i>"]
        page <-- "postMessage, nonce-keyed channel" --> content
        content <-- "runtime Port" --> background
        popup --- background
        background <-- "connectNative Port" --> appex
    end
    subgraph agent["WebSerial agent"]
        sessions["chooser sessions<br>per-origin grant store"]
        serialcore["SerialCore<br>IOKit · termios I/O"]
        sessions --- serialcore
    end
    appex <-- "XPC" --> sessions
    serialcore --- devices["/dev/cu.*"]
```

Serial I/O lives in the main app — a faceless launchd agent — not the sandboxed app extension, which is a thin relay. The toolbar popup draws the chooser and site settings, but the agent decides what it may show and what a selection may grant. Design rationale and alternatives are recorded in [docs/decisions/](docs/decisions/).

## Security model

- Pages can never enumerate devices. The chooser's device list exists only in the toolbar popup, for one pending request; `getPorts()` returns only ports already granted to that origin.
- Grants are per origin and per device, last for the Safari session unless you choose to remember them, and are revocable from the popup. Revoking closes any open connection at once.
- Origin identity comes from browser-asserted extension metadata, never from the page. Cross-origin frames are refused, and `requestPort()` requires a user gesture, checked outside the page.
- Plain-HTTP sites get a warning chooser instead of a refusal; granting under that warning is the consent.
- No network code, no telemetry.

## Building

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full setup, test matrix and release process. Building requires Xcode 16+, [XcodeGen](https://github.com/yonaskolb/XcodeGen), Node 20+, and `socat` for the SerialCore PTY tests.

```sh
make build        # build extension JS, generate the Xcode project, build the app
make test         # extension unit tests + SerialCore tests
make build-unsigned  # CI-style build without code signing
```

To run your build in Safari, set your team ID and Developer ID identity in `app/Config/Local.xcconfig` (copy the `.template`), store notarization credentials with `xcrun notarytool store-credentials`, then run `make install`. It builds a Release app, notarizes and staples it, re-registers the appex, and relaunches Safari. Launch WebSerial.app once, then enable the extension in Safari's settings.

Every build Safari loads is notarized; the project does not use Safari's "Allow Unsigned Extensions". `WEBSERIAL_DEV=1 make install` adds `window.__webserialDev` hooks for driving the bridge from a page.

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
