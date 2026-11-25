# M3 — Security core

- [x] Native chooser window: device list, origin displayed prominently, filters applied natively (UI-free core in `Bridge/Chooser.swift`, non-activating floating panel in the app; ADR 0009, 0010)
- [x] Grant store in App Group container (0600): per-origin + per-device, ephemeral and persistent grants (verified on disk: 0600 file in 0700 dir; persistent grant survived an agent restart under the same handle)
- [x] Origin plumbing end-to-end from background `sender` metadata; native side keys everything on it (cross-origin frames refused, checked in Safari)
- [x] Management UI: list grants, revoke (takes effect on live connections), insecure-origin exceptions (ADR 0002) — revoking an in-use port from the window verified manually in Safari: live read stopped at once with "NetworkError: permission for this port was revoked"
- [x] `getPorts()` returns only granted ports; `forget()` works (Safari + CP2102: held read failed with NetworkError 122 ms after forget, device lock released)
- [x] XPC peer validation enforced (same team ID + appex bundle ID) (`scripts/xpc-peer-test.sh` against the installed agent)
- [x] App runs as accessory (LSUIElement) with windows only for chooser/management (Finder launch hands off to the launchd agent; ADR 0010)
- [x] Security tests: no enumeration without grant, no cross-origin leakage, revocation, foreign XPC client rejected (`BridgeTests/SecurityTests.swift`, `extension/tests/security.test.ts`, `scripts/xpc-peer-test.sh`)
- [x] Human verification: one real chooser flow (no dev hook) — verified: nothing preselected, Escape → NotFoundError, CP2102 selected and granted; page saw only the opaque handle + VID/PID
