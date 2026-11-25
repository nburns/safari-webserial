# M5 — Robustness

- [ ] Surprise unplug mid-transfer: fatal stream error + disconnect event, no fd leaks
- [ ] App crash/restart recovery; appex relay reconnects; polyfill surfaces NetworkError
- [ ] Safari quit/tab close releases ports promptly
- [ ] Exclusive-access arbitration: two browsers (Safari + STP), one device
- [ ] Protocol fuzzing on the native side (extension input is untrusted)
- [ ] Kill-and-reconnect test matrix (kill each process at each lifecycle stage)
- [ ] 1200-baud Arduino touch reset works (open/close timing)
- [ ] Per-origin fair quotas (open streams, calls in flight, share of the native rate budget) so one origin, or a set of subdomains, cannot starve others; today's caps are global (M1 review)
