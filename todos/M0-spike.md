# M0 — Validation spike

Throwaway code; findings land as ADRs in `docs/decisions/`.

- [ ] `connectNative` port lifecycle in current Safari: does a persistent background page (vs MV3 service worker) keep the port alive through idle periods? Pick the manifest strategy from the result (current manifest uses `background.scripts` as a placeholder)
- [x] Sandboxed appex → un-sandboxed app XPC over app-group Mach service: confirm the pattern works at runtime, including app launch-on-demand via `NSWorkspace` (works only as a launchd agent; launchd, not `NSWorkspace`, does the on-demand launch - ADR 0003. Validated with a sandboxed stand-in client; in-Safari confirmation rides on the measurement item)
- [x] Confirm XPC peer code-signature validation (team ID + bundle ID) rejects a foreign client (ADR 0004)
- [ ] Measure round-trip latency and throughput of the full page→native→page relay with 64 KB payloads
- [ ] Write ADR(s) recording manifest strategy, XPC topology, and measured numbers (XPC topology: ADR 0003, peer validation: ADR 0004; manifest strategy and relay numbers pending)

Harness for the open items: `spike/install-variant.sh <mv3-scripts|mv3-persistent|mv3-sw|mv2-persistent>` builds the app with the spike background/content scripts; serve `spike/page/` on `http://localhost:<port>/` and drive `window.spike` (`status`, `rtt`, `pipelined`) from the page. XPC stand-in clients: `spike/xpc-client/build.sh <outdir> <team-id>`. If Safari doesn't list the extension, run `codesign --verify --deep --strict` on the built app: Safari silently hides extensions whose seal is broken, so never modify a built product after `xcodebuild`.
