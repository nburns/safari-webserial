# Agent / contributor guide

Safari Web Extension + native macOS host implementing the Web Serial API (`navigator.serial`) for Safari. Read `README.md` for architecture and `docs/decisions/` for settled design decisions before proposing changes.

## Commands

```sh
make ext            # build extension TS -> extension/dist
make generate       # xcodegen generate (app/WebSerial.xcodeproj, gitignored)
make build          # full build (signing per app/Config/Local.xcconfig)
make build-unsigned # CODE_SIGNING_ALLOWED=NO, used by CI
make install        # Release build, notarize, re-register appex, relaunch Safari (WEBSERIAL_DEV=1 adds page dev hooks)
make test           # extension vitest + SerialCore swift test
make clean
```

Extension-only: `cd extension && npm run build | test | typecheck | lint`.
SerialCore-only: `cd app/SerialCore && swift test` (needs `socat` for the PTY suite). Real adapter: `scripts/hardware-test.sh /dev/cu.<device> [--loopback] [--esp32] [--replug]`.

## Hard rules

- Priorities, in order: **secure/privacy-preserving > robust > fast**. Never trade down.
- Security invariants (violating any of these is a bug, not a tradeoff):
  - Pages never see device lists; enumeration stays native. `getPorts()` only returns granted ports.
  - Origin identity comes from browser-asserted `sender` metadata in the background script, never from page-supplied data.
  - The native side treats the extension as untrusted input: strict schema validation on every message.
  - The XPC listener validates the connecting process's code signature.
  - Insecure origins get a warning chooser; grants are the only consent (ADR 0015). The insecure tag is computed natively from the browser-asserted origin, never page-supplied.
  - No network code anywhere in the project.
- Full Web Serial spec compliance is the target; behavior is defined by https://wicg.github.io/serial/ and verified against the WPT `serial/` suite. Don't invent semantics.
- The appex is a thin relay (ADR 0001). Serial I/O, grants and every permission decision belong to the main app, a faceless agent. All UI is the extension's toolbar popup (ADR 0011); the app enforces chooser sessions and accepts `ui.*` requests only without a page origin.

## Conventions

- TypeScript: strict mode, no runtime dependencies in shipped extension code. esbuild bundles; vitest for tests.
- Swift 6 with strict concurrency; the app has no UI beyond one alert on Finder launch. SerialCore stays UI-free and testable against PTYs (`socat`).
- `project.yml` (XcodeGen) is the source of truth; never edit or commit `*.xcodeproj`.
- Generated or local files (dist/, xcodeproj, Local.xcconfig) are gitignored; don't add build output to git.
- Shell scripts: `set -euo pipefail`, quote all expansions, `--` before file args; must pass shellcheck.
- Record significant design decisions as numbered ADRs in `docs/decisions/`.
- Milestone work is tracked in `todos/M*.md` checklists; tick items as they land.
- Bridge protocol changes require bumping `PROTOCOL_VERSION` (extension/src/protocol) and updating `docs/protocol.md`.
