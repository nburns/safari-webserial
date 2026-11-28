# M6 — Release

- [x] Perf pass: latency + throughput measured against M0 baseline; read coalescing tuned (`docs/performance.md`: transmit-pump fix brings the esptool write phase to native parity, 28.2 s → 16.0 s; linger knobs kept)
- [ ] Hardware matrix: ESP Web Tools flash @ 921600, web.esphome.io flash + logs, ESPHome dashboard in Home Assistant (HTTPS and plain HTTP with the warning chooser), Arduino touch reset, MicroPython REPL on CP210x
  - [x] esptool-js flash + verify @ 921600 on the CP2102/ESP32: 4 of 4 passes after the fix on the dev build, and 1 of 1 on the hookless DMG build (write 16.3 s) (`test-harness/esptool.html`)
  - [ ] ESP Web Tools install (10.5.2 hard-codes 115200; 921600 is covered by esptool-js above): user-run pending on the hookless build (RELEASE-TESTING.md §3)
  - [ ] web.esphome.io flash + logs: user-run pending (RELEASE-TESTING.md §4)
  - [ ] ESPHome dashboard in Home Assistant, plain HTTP with the warning chooser: user-run pending (RELEASE-TESTING.md §6); HTTPS not available on this HA
  - [x] Arduino 1200-baud touch: timing re-verified on the CP2102 (ADR 0013); real-Arduino confirmation remains manual (RELEASE-TESTING.md §7)
  - [x] MicroPython REPL on CP210x from a Safari page: scripted interactive session passes 13/13 steps (`test-harness/repl.html`) on the dev build and the hookless DMG build
- [x] Notarized DMG (`make release-dmg`, `scripts/release.sh`); GitHub Actions release workflow (`.github/workflows/release.yml`, actionlint clean, not run: no remote)
- [ ] README: install guide with chooser screenshots, troubleshooting (guide and troubleshooting done; screenshots wait for the popup polish sign-off)
- [ ] CONTRIBUTING.md finalized; cut v1.0.0 (CONTRIBUTING done; tag + GitHub Release after the final DMG)
- [x] Release pipeline asserts the shipped `polyfill.js` has no dev hooks (`__webserialDev` absent; built without `WEBSERIAL_DEV`): `scripts/check-release-bundle.sh` in release.sh and the workflow; `extension/tests/release-check.test.ts` proves it fails on a dev build
