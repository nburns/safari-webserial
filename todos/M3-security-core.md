# M3 — Security core

- [ ] Native chooser window: device list, origin displayed prominently, filters applied natively
- [ ] Grant store in App Group container (0600): per-origin + per-device, ephemeral and persistent grants
- [ ] Origin plumbing end-to-end from background `sender` metadata; native side keys everything on it
- [ ] Management UI: list grants, revoke (takes effect on live connections), insecure-origin exceptions (ADR 0002)
- [ ] `getPorts()` returns only granted ports; `forget()` works
- [ ] XPC peer validation enforced (same team ID + appex bundle ID)
- [ ] App runs as accessory (LSUIElement) with windows only for chooser/management
- [ ] Security tests: no enumeration without grant, no cross-origin leakage, revocation, foreign XPC client rejected
