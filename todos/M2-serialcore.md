# M2 — SerialCore

- [x] IOKit enumeration: /dev/cu.* with USB VID/PID/serial number, product strings
- [x] Device identity stable across replug (VID/PID/serial key)
- [x] Open/close with exclusive access; configure baud (incl. non-standard), data bits, stop bits, parity, flow control
- [x] Read via DispatchSourceRead; write with drain; buffer limits
- [x] setSignals/getSignals (DTR/RTS/CTS/DCD/DSR/RI), break (TIOCSBRK)
- [x] Hotplug connect/disconnect notifications (event path covered by `scripts/hardware-test.sh <dev> --replug`, interactive)
- [x] Integration tests against `socat` PTY pairs (no hardware required)
- [x] Opt out of App Nap while ports are open (`ProcessInfo.beginActivity`, latency-critical): M1 saw 5-6% timer leeway on the launchd-spawned app (ADR 0007)
