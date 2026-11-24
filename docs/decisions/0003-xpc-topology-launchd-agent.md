# ADR 0003: The main app vends its XPC service as a launchd agent (SMAppService)

Status: accepted (2026-11-24)

## Context

ADR 0001 puts serial I/O in the un-sandboxed main app and has the sandboxed appex reach it over an app-group Mach service, launching the app on demand via `NSWorkspace`. The M0 spike (macOS 27.0.1, Xcode 27.2, Developer ID signed, team `45T95LQM6S`) tested that at runtime with a stand-in client: a command-line binary signed with the appex's identifier, App Sandbox, and the same app-group entitlement as the appex.

Findings:

- **An app launched by LaunchServices cannot vend a Mach service by name.** `NSXPCListener(machServiceName: "45T95LQM6S.io.burns.webserial.xpc")` resumes without error in a Finder/`open`-launched app, but every lookup fails with `Connection init failed at lookup with error 3 - No such process`. Only launchd-declared `MachServices` are reachable.
- **Declaring the service through `SMAppService.agent(plistName:)` works.** A plist in `Contents/Library/LaunchAgents/` with `BundleProgram = Contents/MacOS/WebSerial` and `MachServices = { "<TEAM>.io.burns.webserial.xpc": true }`, registered once from the app, made the name resolvable. `register()` returned status `enabled` immediately (no approval prompt on this machine; macOS posts a "background item added" notification and lists it under Login Items & Extensions, where the user can disable it).
- **Sandboxed lookup is allowed only for the app-group-prefixed name.** The sandboxed client reached `45T95LQM6S.io.burns.webserial.xpc`; any other name failed with `error 159 - Sandbox restriction`.
- **launchd launches the app on demand.** With the app not running, the sandboxed client's first message spawned it and got a reply in 87-124 ms end to end. No `NSWorkspace` call is needed on this path.
- **One instance.** Opening the app from Finder while the launchd-spawned instance runs activates that instance; no second process.
- **Throttling.** If the app exits within 10 s of being spawned, launchd's throttle delays the next on-demand launch by up to 10 s. Relaunch after a normal quit of a longer-lived instance took 120 ms.
- `NSWorkspace.openApplication(at:)` does work from the sandboxed client (it launched the app), but the app it launches still cannot serve the Mach name, so it is useless on its own as the launch mechanism.

## Decision

The main app registers itself as a launchd agent via `SMAppService.agent` with an app-group-prefixed `MachServices` entry (`$(TeamIdentifierPrefix)io.burns.webserial.xpc`, generated at build time from `DEVELOPMENT_TEAM`). The agent's program is the main app executable, so serial I/O, grants, and the chooser stay in one process (ADR 0001 unchanged in substance). The appex connects with `NSXPCConnection(machServiceName:)` and relies on launchd for launch-on-demand. This replaces the `NSWorkspace` launch path in ADR 0001's consequences.

Alternatives rejected:

- Plain `NSXPCListener(machServiceName:)` in a LaunchServices-launched app: does not work (above).
- A separate headless helper (login item or agent) owning serial I/O: works the same way at the XPC level but splits port ownership from the chooser UI, which ADR 0001 deliberately avoided.

## Consequences

- The app must call `register()` (first launch) and surface `SMAppService.status`: if the user disables the background item, lookups from the appex fail and the extension must report "WebSerial is disabled in Login Items" instead of hanging. The appex may fall back to `NSWorkspace` to open the app's UI so it can explain this.
- The agent is spawned with no RunAtLoad/KeepAlive, so it runs only when Safari needs it; the app may quit itself when idle and launchd will respawn it.
- The relay (M5) must tolerate up to ~10 s of launchd throttling after a crash-on-start and should not treat the first failed lookup as fatal.
- XPC hop cost is negligible (measured with the stand-in client, 1000 sequential echoes each): 64 B p50 0.03 ms; 64 KB p50 0.08 ms / p99 0.17 ms (~800 MB/s each way); 1 MB p50 0.20 ms. Confirms ADR 0001's assumption that the native-messaging hop dominates.
- Confirmed from inside Safari's appex process: the Safari-hosted, sandboxed appex reached the launchd-vended service and passed the code-signing requirement (ADR 0004) on every full-chain measurement in ADR 0006.
