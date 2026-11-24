# M0 — Validation spike

Throwaway code; findings land as ADRs in `docs/decisions/`.

- [ ] `connectNative` port lifecycle in current Safari: does a persistent background page (vs MV3 service worker) keep the port alive through idle periods? Pick the manifest strategy from the result (current manifest uses `background.scripts` as a placeholder)
- [ ] Sandboxed appex → un-sandboxed app XPC over app-group Mach service: confirm the pattern works at runtime, including app launch-on-demand via `NSWorkspace`
- [ ] Confirm XPC peer code-signature validation (team ID + bundle ID) rejects a foreign client
- [ ] Measure round-trip latency and throughput of the full page→native→page relay with 64 KB payloads
- [ ] Write ADR(s) recording manifest strategy, XPC topology, and measured numbers
