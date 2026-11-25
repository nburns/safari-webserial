# ADR 0014: Zero-idle agent: heap returned, exit when nothing needs it

Status: accepted (2026-11-25)

## Context

The agent (ADR 0003) is launched on demand by launchd and, until now, stayed resident until logout. Measured on the running agent after heavy M5 testing (macOS 27.0.1): 0.0% CPU and no idle wakeups (good), but an 18 MB footprint, of which ~3.5 MB were live heap objects and ~9 MB were dirty malloc pages holding nothing. `heap` also listed 2,836 `OS_xpc_rich_error` objects that kept growing.

Three changes were approved: return freed pages when the agent goes idle, find and fix the `OS_xpc_rich_error` growth, and exit when nothing needs the process.

## Findings

### Freed pages

- `malloc_zone_pressure_relief(NULL, 0)` returns **0 bytes** on macOS 27 for every case tried: in the agent after the last stream or client went away, and in a standalone C program after freeing 16 MB of 2 KB blocks, for each zone, with `goal = SIZE_MAX`, and with `MallocNanoZone`/`MallocXzoneEnabled` set. Medium and large blocks (200 KB to 3 MB) are already returned on `free`.
- The dirty pages are fragmentation in the magazine allocator's small zone. Most of it comes from startup, not traffic: a freshly launched agent that has answered one `hello` is already at 11 MB, with 6.4 MB of `Malloc Small` dirty for 2.4 MB of live heap (65% fragmentation per `vmmap`). The Public Suffix List parse and AppKit/IOKit setup allocate and free a lot of small blocks.
- `MallocSpaceEfficient=1` makes malloc give back freed small-block pages right away. With it, the same startup measures 7.0 MB footprint, 2.5 MB `Malloc Small` dirty and 3.2 MB reclaimable, so dirty is about the live size. In the standalone test, freeing 16 MB of 2 KB blocks dropped the footprint from 17.3 MB to 1.2 MB. Throughput did not change: 10,003 bridge calls on one connection took 4.17 s with it and 4.09 s without.

### `OS_xpc_rich_error` growth

- Exactly one leaks per accepted XPC connection, and none per message. On one connection, 10,003 calls (accepted and rejected ones mixed) added 0. With a fresh connection every 70 calls, 10,003 calls added 142, one for each of the 143 connections.
- `leaks` reports each one as a ROOT LEAK of 368 bytes (the error plus its children): no object anywhere references it. Nothing in our code holds it.
- Allocation backtrace (`MallocStackLogging`, standalone repro): `_xpc_connection_unpack_message` → `_xpc_connection_check_peer_requirement` → `_xpc_peer_requirement_handle_code_signing_match` → `xpc_rich_error_create_no_copy`. libxpc creates a rich error when the peer **passes** the code-signing requirement and never releases it. Minimal Mach-service repro, 60 connections each: no requirement leaks 0; `NSXPCConnection.setCodeSigningRequirement` leaks 60; `NSXPCListener.setConnectionCodeSigningRequirement` leaks 60 (120 with both).
- The 2,836 came from test tooling: every `bridge-client`/`xpc-peer-client` run and each connection in the `fuzz-xpc` flood is a new connection. Safari's appex keeps one connection for its lifetime (`AppConnection.shared`), so real use leaks one per appex process.

## Decisions

### Heap

- The launch agent plist sets `EnvironmentVariables = { MallocSpaceEfficient = "1" }`. This one change gets dirty pages down to about the live size, at no measurable cost at the bridge's message rates (ADR 0006/0013 budget 20 messages/s).
- launchd keeps the job definition it was given at registration (SMAppService.h: a changed plist must be re-registered). When the app is opened interactively, it compares the SHA-256 of the bundled plist with the digest it stored when it last registered. If they differ, it unregisters and registers again; this kills a running agent, which launchd relaunches on demand. A user who turned the agent off (`requiresApproval`) is left alone. Existing installs pick up the change the next time the app is opened from Finder. Fresh installs get it on first registration.
- On every idle transition the agent still calls `malloc_zone_pressure_relief(NULL, 0)` on a utility queue: when the bridge goes quiescent (last stream closed, last chooser settled) and when the last XPC client leaves. It measured 0 bytes here, but it is cheap, runs only on those transitions, and can return pages on other OS versions (deployment target macOS 14). It logs the bytes returned at info level.

### `OS_xpc_rich_error`

- This is an OS bug, and our code cannot release the object. We keep the code-signing requirement on every connection. Security outranks 368 bytes per connection, and every alternative is weaker or a transport rewrite: a pid-based check in `shouldAcceptNewConnection` can race pid reuse, the audit token is private API on `NSXPCConnection`, and Swift `XPCPeerRequirement` lightweight requirements need the `XPCListener`/`XPCSession` API on both sides.
- The leak is bounded instead. The appex reuses one connection, so a Safari session leaks one per appex process, and the agent exiting when idle (below) frees everything. To be filed with Apple as a Feedback with the repro (a Mach-service `NSXPCListener` that sets `setCodeSigningRequirement`, plus a matching client that connects and exits).
- `bridge-client churn <calls> [calls-per-connection]` reproduces the census: it prints the agent's `OS_xpc_rich_error` count and footprint before and after.

### Exit when idle

The agent exits with `exit(0)` once **all** of these hold, continuously, for a 60 s grace period:

- no open streams or ports, counting ports still being opened;
- no `requestPort` waiting at the chooser;
- no session grants. They live only in this process (ADR 0009/0011) and would be lost. Remembered grants are on disk and survive;
- no connected XPC clients. The listener counts connections it accepts and their invalidations;
- nothing else holding the process (an alert from a Finder reopen is on screen).

Mechanics:

- `BridgeService` publishes a `BridgeActivity` (open streams, pending choosers, session grants) whenever it changes. It does this after every request, every teardown, chooser settlement (including the abandonment sweep), reconcile and browser-quit cleanup.
- `IdlePolicy`, in the Bridge module and unit-tested, combines that activity with the client count. `IdleController`, on the main actor, owns a single one-shot `DispatchSourceTimer`. It arms the timer when every condition holds and cancels it on any activity, so a cancelled timer never wakes the process. Apart from that one pending timer, there are no timers and no polling. Measured with the agent resident holding a session grant: 0.0% CPU, 0 idle wakeups over three 30 s `top` samples.
- When the timer fires, the agent closes the listener's admission gate if no client is connected (checked and set under one lock). It then re-reads the service's activity, and exits if still idle; otherwise it reopens the gate. Testing showed that `NSXPCListener.suspend()` does not stop new connections, hence the gate. A connection that arrives in the instant before `exit` is refused. The appex resends once after 250 ms (ADR 0013), and that resend reaches the next instance. Requests are idempotent by protocol design.
- The 60 s grace period is at least the service's `chooserResultRetention` (60 s), so no finished `requestPort` answer is still waiting to be re-read when the process goes. A fresh agent that nobody connects to arms the timer at launch.
- The launchd plist has no `KeepAlive` or `RunAtLoad`. After an exit, launchd reports `state = not running`, `last exit code = 0`, and does not respawn the agent until the next lookup of the Mach service.

What this means with Safari running: Safari's appex process keeps its XPC connection open for as long as Safari runs (observed for 1 h 40 min). So in practice the agent exits about 60 s after the last browser quits, or after its appex goes away. It does not exit while Safari is open and idle; there it stays resident at the reduced footprint. Exiting while a connected appex is idle would be safe for in-memory state, but it could show a stalled page an epoch change (`serial.watch` epochs restart at 0 in a new process). This ADR keeps the conservative condition.

No protocol change: `PROTOCOL_VERSION` is unchanged.

## Measurements

macOS 27.0.1, notarized dev build (`WEBSERIAL_DEV=1 make install`), CP2102 on `/dev/cu.usbserial-0001`.

| | Before | After |
| --- | --- | --- |
| Agent after heavy M5 testing | 18 MB footprint, ~9 MB free-but-dirty heap | n/a (exits when idle) |
| Fresh agent, one `hello` | 11 MB; `Malloc Small` 6.4 MB dirty; live heap 2.4 MB | 7.0 MB; `Malloc Small` 2.7 MB dirty; live heap 2.5 MB |
| After 2 × 10,003 churn calls | 11.2 MB; 6.9 MB dirty | 7.2 MB |
| Resident with a session grant, after opening and closing the CP2102 | 11 MB; 6.7 MB dirty; 0 idle wakeups | 7.1 MB; 2.7 MB dirty; 0 idle wakeups |
| `OS_xpc_rich_error`, 10,003 calls on one connection | +0 | +0 |
| `OS_xpc_rich_error`, 10,003 calls over 143 connections | +142 | +142 (OS leak, freed at exit) |
| 10,003 calls, wall time | 4.09 s | 4.17 s |

Idle exit and relaunch:

- No clients, no session grants: the agent exited 61-65 s after the last client left, every time (timer leeway 5 s). This was seen five times: after `bridge-client` runs, after revoking a session grant, and 65 s after Safari quit (Safari's quit also ended its session grants).
- With a session grant held, or with Safari's appex connected, the agent stayed resident (observed for over 80 s past the grace period).
- Cold start through launchd, measured as a whole `bridge-client hello` process run: 138, 147, 154 ms. A warm run of the same client takes 11-15 ms, so launch costs about 130 ms (M0: 87-124 ms). The very first launch after installing a new build took 442 ms (signature and notarization checks on a new binary).
- End to end in Safari after an idle exit: Safari was relaunched and the agent was not running. Loading a localhost test page started the appex and, on demand, the agent. `getPorts()` returned the remembered port (8 ms). A `requestPort` answered by the dev chooser hook returned the same port handle as before the exit (1.7 s, mostly the input guard). The page's `connect`/`disconnect` listeners saw no events. The hotplug observer is set up again by the first `serial.watch` or `port.open` in the new process. Device enumeration was correct after relaunch, but a physical unplug after relaunch was not re-tested here (ADR 0013 covers unplug in general).

## Consequences

- Idle cost with no browser using the extension is zero: no process.
- Opening WebSerial.app from Finder after an update re-registers the agent if its plist changed. Until then an existing install runs with the old plist.
- A request that arrives during the exit costs one 250 ms appex resend plus a cold start (~130 ms).
- Item for M6: decide whether the agent should also exit while an idle appex stays connected. That needs either `serial.watch` epochs that survive a restart, or a polyfill that ignores epoch changes across an agent restart (a protocol change).
