# Contributing

Before proposing a design change, read:
- `README.md`: what the project is and how it fits together;
- `AGENTS.md`: conventions and the security invariants;
- `docs/decisions/`: the ADRs;
- `docs/protocol.md`: the bridge protocol.

Priorities, in order: secure and privacy-preserving, robust, fast. A change never trades down that list.

## Prerequisites

| Tool | Why | Install |
| --- | --- | --- |
| Xcode 16 or later (Swift 6) | app, appex, SerialCore | App Store |
| XcodeGen | generates `app/WebSerial.xcodeproj` from `app/project.yml` | `brew install xcodegen` |
| Node 20 or later (22 in CI) | extension build, lint, tests | `brew install node` |
| socat | SerialCore's PTY test suite | `brew install socat` |
| shellcheck | every `*.sh` must pass it | `brew install shellcheck` |
| actionlint (optional) | checks `.github/workflows/*.yml` | `brew install actionlint` |

Run `npm ci` in `extension/` once. `test-harness/` has its own `npm ci`, for the hardware and WPT pages only.

## Make targets

| Target | What it does |
| --- | --- |
| `make ext` | builds the extension (`extension/dist`) with esbuild |
| `make generate` | `make ext`, then `xcodegen generate` |
| `make build` | Debug build, signed per `app/Config/Local.xcconfig` |
| `make build-unsigned` | Debug build with `CODE_SIGNING_ALLOWED=NO` (CI, and contributors without a certificate) |
| `make test` | extension vitest suite and SerialCore `swift test` |
| `make install` | Release build, notarized and stapled, registered with pluginkit, Safari relaunched |
| `make release-dmg` | the release DMG (`scripts/release.sh`, below) |
| `make clean` | removes `extension/dist`, the generated project and SwiftPM build state |

Narrower loops:
- `cd extension && npm run build | test | typecheck | lint`
- `cd app/SerialCore && swift test`

`project.yml` is the source of truth. Never edit or commit `*.xcodeproj`.

## Test matrix

| Layer | Command | Needs |
| --- | --- | --- |
| Extension unit and protocol tests, the vendored WPT `serial/` suite against the polyfill, the release dev-hook gate | `cd extension && npm test` | Node |
| Lint, types | `npm run lint`, `npm run typecheck` | Node |
| SerialCore and bridge: PTY I/O, validation, quotas, structured fuzzing (`WEBSERIAL_FUZZ_SEED`, `WEBSERIAL_FUZZ_ITERATIONS`) | `cd app/SerialCore && swift test` | socat |
| Shell scripts | `git ls-files -z -- '*.sh' \| xargs -0 shellcheck --` | shellcheck |
| Real adapter, no browser | `scripts/hardware-test.sh /dev/cu.<device> [--loopback] [--esp32] [--replug]` | a USB serial adapter |
| Installed agent over XPC: kill matrix, 1200-baud touch, XPC fuzzing | `scripts/bridge-client.sh hello \| grant \| touch \| matrix \| fuzz-xpc …` | `make install` |
| WPT in Safari | `node test-harness/server.mjs`, then open `http://localhost:8765/` | `make install`; `npm run build:testing` in `extension/` |
| Hardware pages in Safari (`/esptool`, `/repl`, `/perf`, `/espwebtools`, `/exclusive`) | `node test-harness/server.mjs` | `WEBSERIAL_DEV=1 make install` for `/perf`, an ESP32 board for the rest |
| Release acceptance (manual) | [RELEASE-TESTING.md](RELEASE-TESTING.md) | the notarized DMG |

CI (`.github/workflows/ci.yml`) runs lint, typecheck, shellcheck, `make test` and `make build-unsigned` on every push.

## Signing setup

Safari loads only extensions it trusts. This project never uses "Allow Unsigned Extensions": every build Safari loads is Developer ID signed and notarized.

**With an Apple Developer account:**
1. Copy `app/Config/Local.xcconfig.template` to `app/Config/Local.xcconfig` (gitignored) and set your team:

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   CODE_SIGN_STYLE = Manual
   CODE_SIGN_IDENTITY = Developer ID Application
   ```

2. Store notarization credentials once, with an app-specific password or an App Store Connect API key:

   ```sh
   xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team>
   ```

3. Run `NOTARY_PROFILE=<profile> make install`. Then open the app once and enable the extension in Safari.
4. `WEBSERIAL_DEV=1 make install` builds with dev hooks:
   - `window.__webserialDev` on pages;
   - the app's unattended chooser defaults (`docs/protocol.md`, "Dev hooks").

   Never ship such a build.

The team ID also names the app group and the agent's Mach service. Your builds use your own, so they do not collide with released builds.

**Without a certificate:**
- `make build-unsigned` compiles everything, and `make test` runs every automated test.
- You cannot load the result in Safari. Changes that need Safari testing can say so in the pull request, and a maintainer runs them.

## Releasing

**What `make release-dmg` (`scripts/release.sh`) does:**
1. Refuses to run with `WEBSERIAL_DEV` set.
2. Builds the extension and a Release app in `build/release/DerivedData`. That copy is separate from the one `make install` uses.
3. Checks that the app, appex, manifest and `package.json` versions agree, and that the signature is Developer ID with the hardened runtime and a secure timestamp.
4. Runs `scripts/check-release-bundle.sh`, which fails if any dev hook is present.
5. Notarizes and staples the app.
6. Packs it into a DMG, then signs, notarizes and staples the DMG.
7. Mounts the image and verifies it as a user would receive it, with `spctl`, `stapler` and the dev-hook gate.
8. Unregisters every intermediate copy from LaunchServices, so Safari keeps using the installed app.

Output: `build/release/WebSerial-<version>.dmg` and its `.sha256`.

**Steps to cut a release:**
1. Bump the version in `app/project.yml` (both targets), `extension/public/manifest.json` and `extension/package.json`.
2. Run `make test` and `make release-dmg`.
3. Go through [RELEASE-TESTING.md](RELEASE-TESTING.md) with the DMG.
4. Tag: `git tag -a v<version> -m "WebSerial for Safari <version>"`.

**The release workflow.** Pushing the tag runs `.github/workflows/release.yml`. It does the same steps on a GitHub macOS runner, using `scripts/ci-signing.sh` and a throwaway keychain, and attaches the DMG and checksum to a draft release.

Repository secrets:
- `APPLE_TEAM_ID`;
- `DEVELOPER_ID_P12_BASE64` and `DEVELOPER_ID_P12_PASSWORD`: the Developer ID Application certificate and its key, exported from Keychain Access as `.p12`;
- `NOTARY_API_KEY_P8_BASE64`, `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID`: an App Store Connect API key with Developer access. Leave the issuer unset for an individual key.

Local equivalents of the workflow steps:

| Workflow step | Local equivalent |
| --- | --- |
| lint, typecheck, shellcheck, `make test` | the same commands |
| signing configuration | your `app/Config/Local.xcconfig` |
| identity and notary import | `scripts/ci-signing.sh setup` then `cleanup` against a scratch `KEYCHAIN_PATH`; with a self-signed identity and `NOTARY_VALIDATE=0` it runs without real secrets |
| build, sign, notarize, staple | `make release-dmg` |
| attach to the release | `gh release create v<version> --verify-tag --draft -- build/release/WebSerial-<version>.dmg build/release/WebSerial-<version>.dmg.sha256` |

## Conventions

- **TypeScript:** strict mode. Shipped extension code has no runtime dependencies and no network APIs (`fetch`, `XMLHttpRequest` and `WebSocket` are lint errors).
- **Swift:** Swift 6 with strict concurrency. SerialCore stays UI-free and testable against PTYs.
- **Shell:** `set -euo pipefail`, every expansion quoted, `--` before file arguments, shellcheck-clean.
- **Generated or local files** (`dist/`, the xcodeproj, `Local.xcconfig`, `build/`) are gitignored. Never commit build output.
- **Bridge protocol changes** bump `PROTOCOL_VERSION` (`extension/src/protocol`) and update `docs/protocol.md`.
- **Design decisions:** record significant ones as a numbered ADR in `docs/decisions/` (`NNNN-short-title.md`: context, decision, consequences, measurements where they exist). Amend an ADR when new evidence changes it; do not rewrite history.
- **Milestones:** work is tracked in the `todos/M*.md` checklists. Tick items as they land.

## Security invariants

The list in [AGENTS.md](AGENTS.md#hard-rules) is non-negotiable. In short:
- pages never see device lists;
- origins come only from browser-asserted metadata;
- the native side validates every message as untrusted input;
- the XPC listener checks the peer's code signature;
- plain-HTTP origins get the warning chooser;
- there is no network code.

Pull requests that weaken any of these will be declined. Report security problems privately to the maintainer rather than in a public issue.
