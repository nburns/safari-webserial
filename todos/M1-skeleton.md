# M1 — Skeleton

- [ ] Extension loads in Safari; background opens the `connectNative` port
- [ ] Content script injects polyfill with per-navigation nonce channel
- [ ] Appex relays native port ↔ XPC service in the main app
- [ ] Page→native→page echo round-trip working end-to-end
- [ ] Bridge protocol v1 envelope + schema validation on both ends; `docs/protocol.md` updated
- [ ] CI: GitHub Actions running `make build-unsigned`, `make test`, `npm run lint`, `npm run typecheck`, shellcheck
