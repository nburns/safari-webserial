# M1 — Skeleton

- [ ] Extension loads in Safari; background opens the `connectNative` port
- [ ] Content script injects polyfill with per-navigation nonce channel
- [ ] Appex relays native port ↔ XPC service in the main app
- [ ] Page→native→page echo round-trip working end-to-end
- [ ] Bridge protocol v1 envelope + schema validation on both ends; `docs/protocol.md` updated
- [ ] Measure Safari's max native-message size (both directions); record in ADR
- [ ] Protocol hello negotiates `maxChunkBytes` (min of both sides' ceilings); flow-control credits denominated in bytes, sender coalesces up to `min(negotiated max, credit)` so chunking is adaptive, not a constant
- [ ] Verify Safari keeps a native request open for tens of seconds (fetch-based reads depend on it; deferred from M0)
- [ ] CI: GitHub Actions running `make build-unsigned`, `make test`, `npm run lint`, `npm run typecheck`, shellcheck
