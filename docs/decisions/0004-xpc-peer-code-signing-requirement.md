# ADR 0004: XPC peers are validated with a code-signing requirement on the connection

Status: accepted (2026-11-24)

## Context

AGENTS.md requires the XPC listener to validate the connecting process's code signature. The Mach service name is reachable by any un-sandboxed process in the user's session, so the name itself is not an authorization boundary. The M0 spike tested `NSXPCConnection.setCodeSigningRequirement(_:)` (macOS 13+) against Developer ID signed clients on macOS 27.0.1.

Requirement used, with the team ID read at runtime from the listener's own signature (`SecCodeCopySigningInformation`, `kSecCodeInfoTeamIdentifier`) rather than hardcoded:

```
anchor apple generic and certificate leaf[subject.OU] = "<TEAM>" and identifier "io.burns.WebSerialExtension"
```

Results (same binary, three signatures):

| Client | Result |
| --- | --- |
| Developer ID, team `45T95LQM6S`, identifier `io.burns.WebSerialExtension`, sandboxed | accepted |
| Developer ID, team `45T95LQM6S`, identifier `io.burns.SomethingElse`, sandboxed | rejected |
| ad-hoc signed, claims identifier `io.burns.WebSerialExtension`, un-sandboxed | rejected |

Rejected clients get `NSXPCConnectionInvalid` (4097) on their first call; libxpc logs `Received message forbidden due to code signing requirement` and the exported object's method is never invoked.

## Decision

The listener sets the requirement above on every incoming connection in `shouldAcceptNewConnection` before `resume()`. The team ID comes from the app's own signature; the identifier is pinned to the appex. No PID-based checks (`processIdentifier` is only used for logging): libxpc evaluates the requirement against the peer's audit token per message, which avoids PID-reuse races.

## Consequences

- The check is only as strong as the peer's integrity. The appex is built with the hardened runtime (`flags=runtime`), and Release builds must not carry `com.apple.security.get-task-allow` (Debug builds do, so a debugger-attached process could drive a Debug appex).
- `anchor apple generic` accepts both Developer ID and Apple Development certificates of our team, so local development builds interoperate. A stricter Release-only requirement could additionally pin the Developer ID leaf marker (`certificate leaf[field.1.2.840.113635.100.6.1.13]`); deferred until release packaging (M6) because it would break mixed dev/release setups.
- Any binary our own team signs with the appex identifier passes; that is inherent to signature-based identity and acceptable.
- Ad-hoc / unsigned builds cannot use the XPC path at all (the listener refuses to start without a team identity), so CI's `build-unsigned` remains build-only.
