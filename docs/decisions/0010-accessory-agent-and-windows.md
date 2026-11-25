# ADR 0010: The app is an accessory agent; Finder launches hand off to it

Status: accepted (2026-11-24); amended by ADR 0011 (no windows: the chooser panel, management window, main menu and `showManager` handoff are gone; a Finder launch shows one alert pointing to the toolbar button). The agent/interactive role split stands.

## Context

The app runs as a launchd agent so the appex can reach its Mach service (ADR 0003). It has no reason to sit in the Dock or menu bar: its only UI is the chooser, which appears because a page asked, and the management window, which appears because the user opened the app. Three constraints shape how windows appear:

- Only the launchd-started instance can serve XPC (ADR 0003), so it must own grants, ports and the chooser. Opening the app from Finder while it is not running starts a second, LaunchServices instance that cannot serve anything.
- Cooperative activation (macOS 14): a background process cannot take focus from the frontmost app (Safari) just by asking.
- The chooser is trusted UI and must be clearly separate from page content.

## Decision

- `LSUIElement` is set: no Dock icon, no menu bar. A minimal main menu still exists so key equivalents work in our windows (Edit for text fields, Close, Quit).
- AppKit lifecycle (`NSApplicationDelegate`) with SwiftUI views in hosted windows: windows are presented on demand rather than declared as scenes.
- The role is decided at launch from `XPC_SERVICE_NAME`, which launchd sets to the job label (`io.burns.webserial.agent`) and LaunchServices to `application.<bundle id>…`.
  - **Agent:** serves XPC, owns the grant store, device monitor and chooser; shows the management window on reopen (Finder open while it runs) or on the `io.burns.webserial.showManager` distributed notification.
  - **Interactive:** registers the agent if needed, starts it (`launchctl kickstart gui/<uid>/io.burns.webserial.agent`), yields activation to it, and posts `showManager` every 250 ms until the agent acknowledges (up to 5 s), then quits. If the agent is not enabled (the user turned it off in Login Items & Extensions) or does not answer, this instance explains and links to the setting instead.
- The chooser is a floating, non-activating `NSPanel`: it can become key and take keyboard input without activating the app, so it works under cooperative activation while Safari stays frontmost. It joins the active Space and full-screen Spaces. Closing it is Cancel.
- The management window is an ordinary titled window with a saved frame; the user opened the app, so it activates.

Rejected:

- A second Mach service for a separate UI process: a whole second XPC surface and its validation, for one window.
- Showing the management UI from the interactive instance and editing the grant file directly: revocation must close live ports, which live in the agent.

## Consequences

- `showManager` can be posted by any local process; its only effect is showing the window. Nothing that changes permissions travels over distributed notifications.
- Quitting the app (Cmd-Q in its windows) ends session grants and closes ports; launchd starts it again on the next request.
- If cooperative activation or panel key-window behavior changes, the chooser could appear without keyboard focus; the M3 end-to-end runs and the manual check record how it behaves on macOS 27.
