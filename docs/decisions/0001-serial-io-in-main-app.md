# ADR 0001: Serial I/O lives in the main app; the appex is a thin relay

Status: accepted (2026-11-24)

## Context

The Safari web extension's native side is an app extension (appex). Appexes are mandatorily sandboxed, and serial device access under App Sandbox requires `com.apple.security.device.serial` — an entitlement documented only in Apple's legacy docs, with unconfirmed behavior in appex context. Apple engineers also state the appex process has no guaranteed lifetime. Distribution is Developer ID (no Mac App Store), so the main app may run un-sandboxed.

## Decision

All serial I/O, the grant store, and the chooser UI live in the un-sandboxed main app. The appex only relays between the `connectNative` port and the app's XPC service (app-group Mach service, peer code signature validated).

## Consequences

- No dependency on an undocumented entitlement.
- Single source of truth for grants and port ownership; exclusive-access arbitration works across Safari and Safari Technology Preview (each has its own appex process).
- The chooser is trusted native UI the appex could not have presented anyway.
- Cost: one extra IPC hop. XPC carries binary natively; the JSON/base64 native-messaging hop is the unavoidable bottleneck, so the XPC hop is negligible at serial data rates (921600 baud ≈ 92 KB/s).
- The app must be launchable on demand from the appex and the relay must tolerate either side restarting (M5). Launch-on-demand is via launchd, not `NSWorkspace`; see ADR 0003.
