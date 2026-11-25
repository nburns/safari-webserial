# M1 — Skeleton

- [x] Extension loads in Safari; background opens the `connectNative` port (lazily, with hello; reopens after worker teardown)
- [x] Content script injects polyfill with per-navigation nonce channel (MAIN-world polyfill at `document_start` claims a transferred `MessagePort`; no `web_accessible_resources`)
- [x] Appex relays native port ↔ XPC service in the main app (opaque JSON relay)
- [x] Page→native→page echo round-trip working end-to-end (notarized build; plus loopback streams through the same path)
- [x] Bridge protocol v1 envelope + schema validation on both ends; `docs/protocol.md` updated
- [x] Measure Safari's max native-message size (both directions); record in ADR (ADR 0007)
- [x] Protocol hello negotiates `maxChunkBytes` (min of both sides' ceilings); flow-control credits denominated in bytes, sender coalesces up to `min(negotiated max, credit)` so chunking is adaptive, not a constant
- [x] Verify Safari keeps a native request open for tens of seconds (fetch-based reads depend on it; deferred from M0) (115 s held and delivered - ADR 0007)
- [x] CI: GitHub Actions running `make build-unsigned`, `make test`, `npm run lint`, `npm run typecheck`, shellcheck (`.github/workflows/ci.yml`; steps verified locally, not yet run on GitHub: no remote)
