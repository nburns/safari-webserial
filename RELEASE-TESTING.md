# Release testing

Manual acceptance for a release DMG, on the notarized, hookless build exactly as users get it. The automated suites (`make test`, CI) run first. Record each result in the table at the end, with the date, macOS and Safari versions, and the DMG's SHA-256.

The rig:
- An ESP32 dev board with a CP2102 (`/dev/cu.usbserial-*`).
- For section 7, an Arduino Leonardo, Micro or Zero class board (native USB, 1200-baud touch bootloader).
- `node test-harness/server.mjs` running for the localhost pages. Run `test-harness/fetch-firmware.sh` once, and `npm ci` in `test-harness/`.

## 1. Install from the DMG

1. Remove development copies first, so Safari cannot load one instead:
   - `pluginkit -m -v -i io.burns.WebSerialExtension` must list only the copy you are about to install;
   - `pluginkit -r <path>` removes any other.
2. Open `WebSerial-<version>.dmg` and drag WebSerial to Applications. Gatekeeper must not complain. These must report `accepted`, `source=Notarized Developer ID`:
   - `spctl --assess -vv --type open --context context:primary-signature WebSerial-<version>.dmg`
   - `spctl --assess -vv --type execute /Applications/WebSerial.app`
3. `scripts/check-release-bundle.sh /Applications/WebSerial.app` prints `ok: no dev hooks`.
4. Open WebSerial once. One alert appears, pointing at the toolbar button. **Open Safari Extensions Settings** opens Safari's Extensions pane.
5. Turn on WebSerial for Safari, then quit and reopen Safari. The extension is listed without "Allow Unsigned Extensions".
6. On any page where the extension is allowed, `typeof window.__webserialDev` in the Web Inspector console is `"undefined"`.

## 2. Chooser and site settings (README screenshots)

1. On `http://localhost:8765/espwebtools`, click **Connect**. The WebSerial popup opens with the chooser, listing the CP2102.
   - Capture the popup: `screencapture -o -w docs/images/chooser.png`, then click the popup.
2. Pick the device, choosing to remember it. The page continues.
3. Open the popup from the toolbar. The site list shows `http://localhost:8765` with the device. Capture it as `docs/images/sites.png`.
4. On a plain-HTTP origin (the Home Assistant in section 6), the chooser shows the insecure-site warning. Capture it as `docs/images/chooser-insecure.png`. Loopback pages are secure contexts, so they never show it.
5. Revoke a grant from the popup. An open port on that site closes at once.

## 3. ESP Web Tools

ESP Web Tools 10.5.2 flashes at 115200 baud: its `flash.js` hard-codes the rate. The 921600 path is covered by `test-harness/esptool.html` (section 5).

1. Allow the extension on `esphome.github.io`, then open <https://esphome.github.io/esp-web-tools/>. Alternatively, use the local harness `http://localhost:8765/espwebtools`, which flashes MicroPython 1.29.0.
2. Click **Connect** and pick the CP2102 in the WebSerial chooser.
3. In the ESP Web Tools dialog, choose **Install** and confirm erasing.
4. Pass:
   - progress runs to 100% and the dialog says **Installation complete**;
   - **Logs & Console** shows the firmware's boot output (MicroPython: the `MicroPython v1.29.0` banner and a `>>>` prompt that answers `1+1`).

## 4. web.esphome.io: flash and logs

1. Build the test firmware with `esphome compile test-harness/esphome/webserial-test.yaml`. The output is `test-harness/esphome/.esphome/build/webserial-test/build/firmware.factory.bin`; a copy may already be in `test-harness/firmware/esphome-webserial-test.factory.bin`.
2. Open <https://web.esphome.io> (the extension must be allowed there). Click **Connect**, pick the CP2102.
3. Choose **Install**, then pick the `.factory.bin` file. Pass: it completes, the device resets, and **Logs** shows `webserial-test alive` every 2 s.
4. Close the logs and disconnect. The port is released: `lsof /dev/cu.usbserial-*` shows nothing.

## 5. esptool-js at 921600 and the MicroPython REPL (localhost pages)

These pages use only the standard API, so they run unchanged on the release build. Each needs a grant for `http://localhost:8765`: click the page's button once and choose the device in the chooser.

1. `http://localhost:8765/esptool`: **Flash**. Pass: `PASS`, the write phase takes ~16 s, and the boot log ends in the MicroPython banner. `test-harness/results/esptool.json` holds the details.
2. `http://localhost:8765/repl?auto&t=<epoch ms>` types an interactive session a key at a time: tab completion, history, Ctrl-C, Ctrl-D, a 400-character line. Pass: `PASS`, and every step in `results/repl.json` is ok.
   - In a shell: `open "http://localhost:8765/repl?auto&t=$(($(date +%s)*1000))"`.

## 6. ESPHome dashboard in Home Assistant over plain HTTP

1. Open the Home Assistant dashboard, for example `http://homeassistant.local:8123`, and log in.
2. Allow the extension on that site.
3. Open **ESPHome** in the sidebar: the add-on's dashboard.
4. On any device card, choose **Logs → Plug into this computer** (or **Install → Plug into this computer** to flash). Click **Connect**.
5. Pass:
   - the WebSerial chooser shows the **insecure-site warning** (plain HTTP; ADR 0015);
   - after choosing the CP2102, the dashboard's serial log view shows the board's output, or the install completes.
6. The popup's site list then shows the `http://homeassistant.local:8123` grant. Revoke it and the dashboard's connection closes.

If Home Assistant is served over HTTPS (Nabu Casa or a reverse proxy), repeat steps 1-6 over HTTPS. The chooser must then show **no** warning.

## 7. Arduino 1200-baud touch reset

Automated checks so far (ADR 0013, re-run in M6): the rate really is applied, close drops DTR (HUPCL), and reopen succeeds, on PTYs and the CP2102. What needs a real native-USB Arduino:
1. With a Leonardo/Micro/Zero-class board plugged in and granted, open its port at 1200 baud and close it, from any page or the Arduino web uploader.
2. Pass:
   - the bootloader starts (the LED pulses);
   - the board re-enumerates under a new product ID and `/dev/cu.usbmodem*` within ~1 s;
   - the page gets `disconnect` for the sketch port and, after granting the bootloader device, `connect` for it;
   - an upload completes within the bootloader's ~8 s window.

## Results

| # | Check | Result | Date / build / notes |
| --- | --- | --- | --- |
| 1 | Install from DMG, Gatekeeper, no dev hooks | | |
| 2 | Chooser, site list, insecure warning, revoke; screenshots | | |
| 3 | ESP Web Tools install + console | | |
| 4 | web.esphome.io flash + logs | | |
| 5 | esptool-js 921600 flash; MicroPython REPL session | | |
| 6 | HA ESPHome dashboard, plain HTTP (warning chooser) | | |
| 6b | HA ESPHome dashboard, HTTPS (if available) | | |
| 7 | Arduino touch reset on real hardware | | |
