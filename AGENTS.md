# Agent guide

Safari Web Extension plus a faceless native macOS agent that implements the Web Serial API (`navigator.serial`) for Safari. Public, released (v1.0.0). Humans start at `CONTRIBUTING.md`; this file is the short, strict version for coding agents.

## Read before changing anything

- `docs/architecture.md`: components, process boundaries, request and data flows.
- `docs/protocol.md`: the bridge protocol, quotas, pacing, dev hooks.
- `docs/decisions/`: ADRs. Read the `Status:` line; later ADRs amend earlier ones (0011 amends 0009/0010, 0015 supersedes 0002's exception list). A settled decision is not reopened without new evidence.
- `CONTRIBUTING.md`: prerequisites, the full test matrix, signing, releasing.

## Hard rules

- Priorities, in order: **secure/privacy-preserving > robust > fast**. Never trade down.
- Security invariants (violating any of these is a bug, not a tradeoff):
  - Pages never see device lists; enumeration stays native. `getPorts()` only returns granted ports.
  - Origin identity comes from browser-asserted `sender` metadata in the background script, never from page-supplied data.
  - The native side treats the extension as untrusted input: strict schema validation on every message.
  - The XPC listener validates the connecting process's code signature.
  - Insecure origins get a warning chooser; grants are the only consent (ADR 0015). The insecure tag is computed natively from the browser-asserted origin, never page-supplied.
  - No network code anywhere in the project. In shipped extension code `fetch`, `XMLHttpRequest` and `WebSocket` are lint errors; don't disable the rule. (`third_party/psl/sync.sh` is the only dev-time fetch.)
- Full Web Serial spec compliance is the target; behavior is defined by https://wicg.github.io/serial/ and verified against the WPT `serial/` suite. Don't invent semantics. Known deviations are recorded in ADR 0012.
- The appex is a thin relay (ADR 0001): no serial I/O, state or protocol logic. Serial I/O, grants and every permission decision belong to the main app. All UI is the extension's toolbar popup (ADR 0011); the app enforces chooser sessions and accepts `ui.*` requests only without a page origin. Don't add windows, menus or settings to the app.
- Grant is consent: no stacked confirmation layers or settings hierarchies; warn at the point of grant. The popup stays one flat list.
- Dev hooks exist only behind `WEBSERIAL_DEV` (`__WEBSERIAL_DEV__` in TS via esbuild `define`, `#if WEBSERIAL_DEV` in Swift). Never compile one unconditionally; `scripts/check-release-bundle.sh` and `extension/tests/release-check.test.ts` gate releases on this.
- Every build Safari loads is Developer ID signed and notarized (`make install`). Never suggest or rely on Safari's "Allow Unsigned Extensions".

## Code map

| Path | What |
| --- | --- |
| `extension/src/polyfill` | page-world `navigator.serial` over a pluggable transport |
| `extension/src/content` | isolated-world relay, nonce-keyed page channel, user-gesture check |
| `extension/src/background` | MV3 service worker: origin attachment, native port, rate limiting, popup routing |
| `extension/src/popup` | toolbar popup: UI-free `model.ts` (tested) plus a thin DOM `view.ts` |
| `extension/src/protocol` | message schema, `PROTOCOL_VERSION`, flow control |
| `extension/src/testing` | fake serial transport and WPT shim (test builds only) |
| `app/Extension` | the appex relay |
| `app/WebSerial` | the faceless agent: XPC listener, idle exit, dev chooser hook |
| `app/SerialCore/Sources/SerialCore` | IOKit enumeration, hotplug, termios I/O |
| `app/SerialCore/Sources/Bridge` | validation, grants, chooser sessions, quotas, message handling (UI-free) |
| `app/Shared` | XPC interface shared by app and appex |
| `scripts/` | install, notarize, release, hardware and XPC test clients |
| `test-harness/` | local pages for WPT-in-Safari and hardware runs; manual, not in CI |
| `third_party/` | vendored WPT tests and Public Suffix List, pinned in `COMMIT`/`COMMITS`. Never hand-edit; re-vendor (`third_party/psl/sync.sh`) |
| `spike/` | M0 measurement spike, historical. Not built or shipped; don't extend it |
| `todos/` | milestone checklists |

## Commands

```sh
make ext            # build extension TS -> extension/dist
make generate       # make ext, then xcodegen generate (app/WebSerial.xcodeproj, gitignored)
make build          # Debug build, signed per app/Config/Local.xcconfig
make build-unsigned # CODE_SIGNING_ALLOWED=NO; works without a certificate, used by CI
make test           # extension vitest + SerialCore swift test --no-parallel
make install        # Release build, notarize, re-register appex, relaunch Safari (WEBSERIAL_DEV=1 adds dev hooks)
make release-dmg    # hookless, notarized DMG in build/release/ (refuses WEBSERIAL_DEV)
make clean
```

- Extension only: `cd extension && npm run build | test | typecheck | lint`.
- SerialCore only: `cd app/SerialCore && swift test --no-parallel` (needs `socat`). Keep `--no-parallel`: cross-suite parallelism races on process-wide state.
- Fuzzing depth: `WEBSERIAL_FUZZ_SEED`, `WEBSERIAL_FUZZ_ITERATIONS`.
- Shell: `git ls-files -z -- '*.sh' | xargs -0 shellcheck --`.
- Real adapter, no browser: `scripts/hardware-test.sh /dev/cu.<device> [--loopback] [--esp32] [--replug]`.
- Installed agent over XPC: `scripts/bridge-client.sh hello | grant | touch | matrix | fuzz-xpc`.

## Before calling a change done

1. Run what CI runs: `npm run lint`, `npm run typecheck` (in `extension/`), shellcheck on shell scripts, `make test`, `make build-unsigned`. Report failures with their output; don't paper over them.
2. A security or validation fix comes with a test that fails without it: `extension/tests/security.test.ts`, `app/SerialCore/Tests/BridgeTests/SecurityTests.swift`, or `FuzzTests.swift` for message parsing.
3. Polyfill behavior changes must keep the vendored WPT suite passing (`extension/tests/wpt.test.ts`). Don't edit the WPT files to make them pass.
4. If the change can only be verified in Safari or on hardware, say so explicitly and name the step (`CONTRIBUTING.md` test matrix, `RELEASE-TESTING.md`). Don't claim it works.

## Change checklists

- **Bridge protocol:** bump the version in all three places, which must match: `PROTOCOL_VERSION` in `extension/src/protocol/index.ts`, `version` in `app/SerialCore/Sources/Bridge/Messages.swift`, `protocolVersion` in `scripts/bridge-client/main.swift`. Update `docs/protocol.md`. Validate new fields on both sides.
- **App version:** `app/project.yml` (both targets), `extension/public/manifest.json`, `extension/package.json`. `scripts/release.sh` fails if they disagree.
- **Xcode project:** edit `app/project.yml` only; never edit or commit `*.xcodeproj`.
- **Design decision:** new numbered ADR in `docs/decisions/` (`NNNN-short-title.md`: context, decision, consequences, measurements). When evidence changes an old one, amend its `Status:` line and add a new ADR; don't rewrite history.
- **Milestones:** tick the matching `todos/M*.md` items as they land.
- **Docs:** `README.md` is reader-facing prose for visitors: no ADR citations, no exhaustive lists. Troubleshooting goes in `docs/troubleshooting.md`, contributor detail in `CONTRIBUTING.md`, wire details in `docs/protocol.md`.

## Conventions

- TypeScript: strict mode, no runtime dependencies in shipped extension code. esbuild bundles; vitest for tests.
- Swift 6 with strict concurrency. SerialCore stays UI-free and testable against PTYs.
- Shell: `set -euo pipefail`, every expansion quoted, `--` before file arguments, shellcheck-clean.
- Generated or local files (`dist/`, `build/`, the xcodeproj, `Local.xcconfig`) are gitignored; never commit build output.
- Commit only when asked. No AI co-author trailers.
