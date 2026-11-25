# ADR 0009: Permission model: origins, grants, port handles and the chooser

Status: accepted (2026-11-24); amended by ADR 0011 (the chooser and management UI moved to the extension popup, with chooser sessions enforced natively) and ADR 0015 (no insecure-origin exceptions: plain-HTTP origins get a warning chooser and the grant is the only consent; the **Insecure origins** section below is historical)

## Context

M3 puts every serial device behind a user decision. AGENTS.md fixes the invariants: pages never see device lists, `getPorts()` returns only granted ports, origins come from browser-asserted `sender` metadata, the native side treats the extension as untrusted, insecure origins need an explicit per-origin grant (ADR 0002). This ADR records how those are met and the choices the spec leaves open.

## Decisions

**Origin.** The background derives the origin from `sender.url` (cross-checked with `sender.origin`) and attaches it to every native request; nothing a page sends can change it. The app keys streams, pending choosers, grants and open ports on it.

**Frames.** Web Serial's permissions policy defaults to `'self'`. The background cannot see an embedder's `allow="serial"`, so it refuses any frame whose origin differs from its tab's top-level origin (`sender.tab.url`), and any sub-frame whose top-level URL is unknown. Same-origin frames work. This is stricter than the spec (delegation to cross-origin frames is unsupported) and keeps the chooser's single origin honest: what it shows is also what the user sees in the address bar.

**User activation.** `requestPort()` needs transient activation (spec). The content script checks `navigator.userActivation.isActive` in the isolated world, on the first call of each request id; the polyfill's re-polls of a pending request pass. Page-world checks would be bypassable; this one is not.

**Grants.** A grant is (origin, device identity, lifetime). Device identity is SerialCore's `DeviceIdentity` (ADR 0008): USB VID/PID/serial/interface, falling back to location and then path. Re-selecting a device an origin already holds returns the existing grant (upgraded to persistent if asked).

- *Session* grants (the default; "Remember this device" unchecked) live in memory and end when the app exits or when Safari or Safari Technology Preview quits (`NSWorkspace` termination notification). With both browsers running, either quitting ends them all: stricter than tracking each, and the app cannot tell which browser a request came from.
- *Persistent* grants live in `<App Group container>/Library/Application Support/WebSerial/permissions.json` with the insecure-origin exceptions: mode 0600 in a 0700 directory, written to a fresh `O_EXCL` temporary file, fsynced and renamed over the old one; symlinks and files owned by another user are refused, a looser mode is tightened. A file that fails to decode or validate is moved aside and the store starts empty (grants nothing) and reports the problem in the management UI.
- Removing permission always takes effect in memory, even if saving fails (the failure is shown: the grant could return after a restart). Adding permission is rolled back if it cannot be saved.

**Port handles.** The handle a page holds is the grant's id: 128 random bits made when the grant is created, never derived from the device. Two origins holding the same device get unrelated handles, so handles cannot be used to correlate origins or fingerprint hardware. Pages learn only the handle and, through `getInfo()`, USB VID/PID (spec). Paths, serial numbers and product strings stay native.

**getPorts** returns the origin's grants whose identity matches a device that is present now (spec "available" ports); a replugged device returns under its old handle.

**Chooser.** Native, UI-free core (`ChooserSession` in the Bridge module). Originally drawn by the app (ADR 0010); since ADR 0011 the extension popup draws it and the app enforces sessions, tokens and the offered list:

- Filters (USB vendor, optional product) are applied before anything is shown; a device outside the filters cannot be selected even programmatically, and the service re-checks the chosen device against the filters before granting.
- Nothing is preselected, and Connect is ignored for 500 ms after the chooser appears, so a keystroke or click aimed at the page cannot grant access.
- The requesting origin is the headline (host in quotes, full origin beneath, plus a warning for plain-HTTP origins).
- One chooser is shown at a time; requests from other origins queue. One pending request per origin; another is `InvalidStateError`.
- The request is held and re-polled like a stream read (docs/protocol.md), so a chooser can stay open longer than any per-attempt timeout. A chooser nobody has re-polled for 45 s (two hold periods plus margin) is closed, so a closed tab does not leave a prompt behind.

**Revocation** (management UI, `forget()`, removing an insecure-origin exception, session end) goes through the bridge service, which updates the store and closes the affected ports before returning; held reads and writes on them fail at once with `NetworkError`. Independently, every request on a port re-checks its grant, so a revocation that bypassed the service still takes effect on the next request.

**Insecure origins** (ADR 0002). Exceptions are exact serialized `http://` origins (scheme, host, port), added only in the management UI behind a warning; https and loopback origins cannot be added (they never need one). The app enforces exceptions on every request. The background keeps a 10 s cache of the list (`config`), so on plain-HTTP pages the content script can learn whether to hand the polyfill a channel without a native round trip each time; the app never learns which plain-HTTP origins the user visits. Cost: a plain-HTTP page load may wake the background and, at most once per 10 s, start the app to refresh the list.

## Consequences

- No request type enumerates devices; tests assert it (no ports without a grant, no device data in replies beyond VID/PID).
- Revoking access mid-transfer is immediate and fatal to the transfer; the management UI confirms before revoking a port that is in use.
- Vendors that reuse one serial number on every unit make those devices indistinguishable to grants (ADR 0008). The service remembers which physical device (registry entry) the user picked for the rest of the session and prefers it on open.
- Non-fatal receive errors are not yet resend-safe across the bridge; M4 handles them with the polyfill's stream semantics.
