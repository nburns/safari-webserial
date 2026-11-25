# ADR 0011: All UI lives in the extension's toolbar popup; the app is a faceless agent

Status: accepted (2026-11-24). Amends ADR 0009 (chooser and management UI) and ADR 0010 (windows, Finder launch). Amended by ADR 0015: `ui.exception.*` and the Insecure Sites group are gone; `ui.chooser.open` tags plain-HTTP origins `insecure`.

## Context

In M3 the app drew a native chooser panel and a management window (ADR 0010). That works, but it is a second app the user has to understand, its panel races Safari for focus under cooperative activation, and the chooser appears outside the browser window it is about. Chrome draws its serial chooser as browser UI anchored to the toolbar. A Safari Web Extension's toolbar popup (`browser.action` popup) is the closest Safari equivalent.

The security invariants (AGENTS.md) are unchanged: pages never see device lists, origins come from browser-asserted metadata, the app validates everything it receives, insecure origins need an explicit grant (ADR 0002). Moving UI into extension code moves the chooser across a trust boundary, so the app has to enforce the decision rather than trust the UI that displays it.

## Spike: can the background open the popup?

Tested on macOS 27.0.1 / Safari 27.0.1 with a notarized build. `browser.action.openPopup()` called from the MV3 background resolves (about 16 ms) and shows the popup anchored to the toolbar button. It also works 3 s and 15 s after the page's gesture, so Safari does not require transient activation for it. The background therefore opens the popup when a tab's first `requestPort` arrives.

Fallback, kept regardless: the toolbar button gets a per-tab badge ("1") while that tab has a pending request, and the page's promise stays pending. If `openPopup()` rejects (a future Safari restricting it, a window without a toolbar button), the failure is logged and the user opens the popup from the badge. No additional timeout applies: the request lives as long as the page keeps re-polling it, and is abandoned 45 s after the last re-poll (ADR 0009), like Chrome's chooser, which stays up until dismissed.

## Decision

**The app has no UI.** `LSUIElement` stays, the chooser panel, management window and main menu are removed. The launchd agent keeps serial I/O, the grant store, origin keying and every enforcement decision. A Finder launch (the interactive role, ADR 0010) registers the agent if needed and shows one alert: WebSerial has no window, use the toolbar button; with a button to open Safari's extension settings (or Login Items settings if the agent needs approval), then quits. Reopen in the agent shows the same alert. Rejected: no reaction at all (a user who double-clicks the app deserves to learn where it went); a menu bar extra (exactly the visible app this change removes).

**Management ops are `ui.*` native requests** (`ui.state`, `ui.revoke`, `ui.exception.add`, `ui.exception.remove`) and chooser ops are `ui.chooser.open/poll/select/cancel` (docs/protocol.md). They carry no envelope origin; one that does is `DataError`, so a page request can never be reinterpreted as a UI request.

**Only the popup can send them.** The background accepts `ui.*` only on a `runtime.Port` named `webserial-ui` whose `sender.id` is this extension and whose sender URL is this extension's `popup.html` (scheme, host and path compared; a popup opened in a tab qualifies). Content scripts and pages are refused: their port names and senders differ, the page-facing call schema excludes every `ui.*` type, and the app rejects a `ui.*` request carrying an origin. The page channel has no path to the popup's port.

**Chooser sessions are native.** A pending `requestPort` (gesture checked in the content script, ADR 0009) creates a `ChooserSession` keyed by origin. The device list exists only inside a *view* of that session:

- `ui.chooser.open {origin}` fails with `NotFoundError` unless that origin has a pending request. It mints a 128-bit random token and returns the filtered device list under per-session opaque ids (no paths or registry ids), the input guard and the TTL.
- The view lives while the popup polls it (`ui.chooser.poll`, every `min(2 s, ttl/3)`). Without a poll for 10 s, the view expires: its token stops working, the request stays pending, and the popup can open a new view. Opening again replaces the previous view (one viewer at a time).
- When the popup closes, the background cancels every session that popup opened, so the page gets `NotFoundError` ("No port selected by the user."). Escape and Cancel do the same.
- `ui.chooser.select {session, device, remember}` grants only if the token is the session's live view, at least 500 ms (input guard) have passed since that view opened, the device id was in the list that view was last offered, and that device is still present and matches the request's filters. Otherwise it is refused and no grant is made. There is no other request that creates a grant.

The popup's model mirrors these rules (nothing preselected, Connect disabled until the guard passes) so the UI never offers an action the app will refuse, but the app's checks are the ones that count.

**Popup look.** The popup follows macOS conventions: the system font at 13/11 px, WebKit system colors (`-apple-system-*`, `CanvasText`) so it follows light/dark, accent color and contrast settings, a transparent background over Safari's popover material, native buttons and checkboxes with default focus rings, a device list that behaves like an `NSTableView` (arrow keys, Home/End, accent selection when focused, double-click to connect), Escape to cancel and Return to connect, and no animation.

## Consequences

- **Trust moves to the extension.** In M3 a compromised extension could not grant itself a device: the chooser was drawn by the app. Now the popup is extension code, and the app cannot tell the popup's `ui.*` requests from any other extension context. The app still guarantees that a grant needs a pending, gesture-initiated request for that origin, a device that request's filters allow, and a selection at least 500 ms after the device list was shown; but an extension that is itself malicious could select on the user's behalf. This is the same position as Chrome, whose chooser is browser code. The extension ships inside the notarized, code-signed app bundle and has no remote code or network access, so replacing it means replacing the app.
- Pages still never see device lists: no page-reachable request returns devices, and `ui.chooser.open` needs both the popup's port and a pending request.
- A user who never opens the popup sees only the badge; the page waits, as with an unanswered Chrome chooser.
- The popup can show one chooser at a time. Other waiting origins are listed in the management view with a Choose button.
- The dev chooser hook (docs/protocol.md) now drives the same `ui.chooser.*` path as the popup, so end-to-end runs exercise the real enforcement.
- If Safari stops allowing `openPopup()` without a gesture, the badge path still works; the spike result above records the behavior on macOS 27.
