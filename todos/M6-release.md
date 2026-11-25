# M6 — Release

- [ ] Perf pass: latency + throughput measured against M0 baseline; read coalescing tuned
- [ ] Hardware matrix: ESP Web Tools flash @ 921600, web.esphome.io flash + logs, ESPHome dashboard in Home Assistant (HTTPS and plain HTTP with the warning chooser), Arduino touch reset, MicroPython REPL on CP210x
- [ ] Notarized DMG; GitHub Actions release workflow (tag → signed, notarized, stapled artifact)
- [ ] README: install guide with chooser screenshots, troubleshooting
- [ ] CONTRIBUTING.md finalized; cut v0.1.0
- [ ] Release pipeline asserts the shipped `polyfill.js` has no dev hooks (`__webserialDev` absent; built without `WEBSERIAL_DEV`)
