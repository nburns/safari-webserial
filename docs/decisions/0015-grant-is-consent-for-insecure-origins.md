# ADR 0015: Grant is consent: plain-HTTP origins get a warning chooser, no exception list

Status: accepted (2026-11-25). Supersedes the exception mechanism of ADR 0002; amends ADR 0009 (insecure origins) and ADR 0011 (`ui.exception.*`).

## Context

ADR 0002 kept `navigator.serial` to secure contexts and let the user add per-origin exceptions for plain-HTTP sites (a LAN Home Assistant) in the popup's Insecure Sites group. A plain-HTTP site therefore needed two decisions before it could open a device: an exception, then a grant in the chooser. The user's judgment: allowing an insecure site "is just the same as allowing a site to access a device." The exception adds a step and a second list to manage, while the grant already names the exact origin and device and is made in a chooser the page cannot draw or drive.

## Decision

**The grant is the only consent.** There is no insecure-origin allowlist anywhere.

- `navigator.serial` is installed on every page whose origin is not opaque, plain HTTP included, before any page script runs, and the content script hands over its channel at once. Everything else is unchanged: opaque origins get nothing, cross-origin frames are refused, `requestPort()` needs transient activation (checked in the isolated world), and `ui.*` stays popup-only.
- The app serves plain-HTTP origins like any other. It no longer refuses an origin for being insecure; what protects a device is its grant, which only a chooser selection creates (ADR 0011).
- **Warning chooser.** `ui.chooser.open` returns `insecure: true` when the requesting origin is not potentially trustworthy. Per platform convention `localhost`, `*.localhost`, `127.0.0.0/8` and `[::1]` count as secure. The app computes the tag from the pending request's origin, which the background took from browser-asserted sender metadata; nothing a page or the popup sends sets it, and an unparseable origin counts as insecure. The popup shows a banner above the device list ("ha.lan:8123 isn't secure. Anyone who can tamper with its network traffic could use the device you choose."). Selecting a device under that banner is the consent. "Remember this device" stays available.
- **Removed:** `config` and `ui.exception.add`/`ui.exception.remove` (protocol v7), `insecureOrigins` in `ui.state`, the background's exception cache and gating, the content script's asynchronous exception check, the popup's Insecure Sites group and its add/remove flow, the grant store's exception entries and `Origin.insecureOrigin(fromUserInput:)`.
- **Popup.** The management view is "Waiting for a Device" (only while requests wait) and "Site Access", the same flat list of every site. With nothing waiting, Site Access is the only group and drops its heading (it keeps an accessible label).

## Exposure tradeoff

Gained: one decision instead of two, one list to manage, and plain-HTTP pages get `navigator.serial` synchronously like secure ones (ADR 0012 previously listed a late, asynchronous appearance as a deviation).

Given up, and the mitigations:

- **Any plain-HTTP page can see the API and open a chooser** after a user gesture, where before only excepted origins could. A network attacker who can inject script into any HTTP page can do the same. Mitigations: the gesture requirement is checked outside the page; one pending request per origin; the chooser shows nothing preselected, ignores Connect for 500 ms and carries the warning banner; the app enforces every grant natively; per-site quotas (ADR 0013) bound what a site can hold. Without a grant a page still sees no devices.
- **A granted plain-HTTP origin is only as trustworthy as the network.** Anyone who can tamper with its traffic, on this network or another one that answers for the same host name, can use that origin's grants, remembered ones included. The banner says this at the moment of the decision. Grants are for that exact origin (scheme, host and port), and Site Access revokes them, closing any open connection at once.
- **Detection.** Plain-HTTP pages can now tell the extension is installed, as HTTPS pages already could.
- **Spec.** The spec marks the API `[SecureContext]`; exposing it on plain HTTP is a deliberate deviation, recorded in ADR 0012.

Rejected: keeping the exception as a hidden prerequisite (the friction remains); a current-tab-scoped popup or disclosure levels (the user rejected that direction; the flat all-sites list stays).

## Migration

`permissions.json` goes from format version 1 to 2. Version 1 also held `insecureOrigins`; loading a version 1 file keeps its grants and rewrites it as version 2 without the exceptions, so they are deleted. If that rewrite fails, the failure is logged, and the inert entries stay until the next successful save. Existing grants are unaffected, including those of plain-HTTP origins, which remain valid under this model.

## Consequences

- The native gate for page requests is the grant check alone, plus the schema's well-formed `http(s)` origin. Tests cover plain-HTTP origins being served, choosers tagged `insecure` for plain HTTP and not for HTTPS or loopback (including `127.0.0.1.evil.com`, which is tagged insecure), exact-origin grant isolation, the removed request types being schema errors on every leg, and the version 1 migration.
- AGENTS.md's invariant becomes: insecure origins get a warning chooser; grants are the only consent.
