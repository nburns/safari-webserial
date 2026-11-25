# M5 — Robustness

Decisions, measurements and the kill matrix: ADR 0013.

- [x] Surprise unplug mid-transfer: fatal stream error + disconnect event, no fd leaks (PTY suite and a physical unplug of the CP2102 in Safari)
- [x] App crash/restart recovery; appex relay reconnects; polyfill surfaces NetworkError
- [x] Safari quit/tab close releases ports promptly (also Safari killed and crashed tabs)
- [x] Exclusive-access arbitration: two browsers (Safari + STP), one device (Safari 27 + Safari Technology Preview, CP2102)
- [x] Protocol fuzzing on the native side (extension input is untrusted)
- [x] Kill-and-reconnect test matrix (kill each process at each lifecycle stage)
- [x] 1200-baud Arduino touch reset works (open/close timing; real-Arduino re-enumeration still to confirm, ADR 0013)
- [x] Per-origin fair quotas (open streams, calls in flight, share of the native rate budget) so one origin, or a set of subdomains, cannot starve others; today's caps are global (M1 review)
- [x] Native message budget re-measured and raised to 20/s; esptool 5/5
