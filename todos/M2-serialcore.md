# M2 — SerialCore

- [ ] IOKit enumeration: /dev/cu.* with USB VID/PID/serial number, product strings
- [ ] Device identity stable across replug (VID/PID/serial key)
- [ ] Open/close with exclusive access; configure baud (incl. non-standard), data bits, stop bits, parity, flow control
- [ ] Read via DispatchSourceRead; write with drain; buffer limits
- [ ] setSignals/getSignals (DTR/RTS/CTS/DCD/DSR/RI), break (TIOCSBRK)
- [ ] Hotplug connect/disconnect notifications
- [ ] Integration tests against `socat` PTY pairs (no hardware required)
