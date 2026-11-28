## What and why

<!-- What changes, and the problem it solves. Link an issue or ADR if there is one. -->

## Checklist

- [ ] `make test` passes (extension vitest + SerialCore `swift test`).
- [ ] `npm run lint` and `npm run typecheck` clean; `*.sh` pass shellcheck.
- [ ] No network APIs in shipped extension code (`fetch`/`XMLHttpRequest`/`WebSocket`).
- [ ] No security invariant in AGENTS.md is weakened.
- [ ] Design change → an ADR in `docs/decisions/`. Bridge protocol change → `PROTOCOL_VERSION` bumped and `docs/protocol.md` updated.
- [ ] Relevant `todos/M*.md` items ticked.
- [ ] If it needs Safari testing and I have no certificate, I said so (a maintainer runs it).
