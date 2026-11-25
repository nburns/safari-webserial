# M2 — SerialCore

- [ ] IOKit enumeration: /dev/cu.* with USB VID/PID/serial number, product strings
- [ ] Device identity stable across replug (VID/PID/serial key)
- [ ] Open/close with exclusive access; configure baud (incl. non-standard), data bits, stop bits, parity, flow control
- [ ] Read via DispatchSourceRead; write with drain; buffer limits
- [ ] setSignals/getSignals (DTR/RTS/CTS/DCD/DSR/RI), break (TIOCSBRK)
- [ ] Hotplug connect/disconnect notifications
- [ ] Integration tests against `socat` PTY pairs (no hardware required)
- [ ] Opt out of App Nap while ports are open (`ProcessInfo.beginActivity`, latency-critical): M1 saw 5-6% timer leeway on the launchd-spawned app (ADR 0007)
