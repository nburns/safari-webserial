<p align="center">
  <img src="assets/icons/toolbar.svg" alt="WebSerial for Safari" width="128" height="128">
</p>

# WebSerial for Safari

The [Web Serial API](https://wicg.github.io/serial/) lets websites read from and write to serial devices: microcontroller boards, 3D printers, and anything else that shows up as a serial port, whether wired directly or through a USB adapter. It's what lets a web page flash firmware, configure hardware or open a console, with the user picking which device the site may use.

Safari doesn't implement Web Serial. WebSerial for Safari adds it on macOS with a Safari Web Extension and a native host app. The extension injects a full-spec `navigator.serial` into the pages you allow; a faceless native agent owns the hardware, the per-site grants, and every permission decision; the device chooser and site settings live in the extension's toolbar popup.

Requires macOS 14 or later.

## Install

1. Download `WebSerial-<version>.dmg` from the releases page. It is signed and notarized; a `.sha256` file is published next to it if you want to verify the download.
2. Drag **WebSerial** into **Applications** and open it once. It has no window, Dock icon or menu — it registers its background service and shows a single alert whose button takes you to the next step.
3. In Safari, turn on **WebSerial for Safari** under **Settings → Extensions**.
4. On a site that uses Web Serial, click the WebSerial toolbar button and choose **Always Allow on This Website**. The extension only runs on sites you allow; `navigator.serial` doesn't exist anywhere else.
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

## Resource usage

WebSerial stays out of the way. The agent isn't a login item that runs all the time: macOS starts it the first time a page asks for serial access, and it exits about a minute after Safari quits. While Safari is open and no port is in use, it sits at roughly 7 MB of memory with no CPU use and no timers or polling, so it never wakes your Mac on its own. While a port is open it asks only that reads not be delayed. Your Mac can still go to sleep as usual. The extension itself only loads on sites you've allowed.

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
