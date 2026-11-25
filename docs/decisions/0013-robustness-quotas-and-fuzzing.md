# ADR 0013: Robustness: failure recovery, per-site quotas, native fuzzing, and the message budget

Status: accepted (2026-11-25)

## Context

M5 hardens the bridge against the failures a serial driver meets in practice:
- devices vanish mid-transfer;
- any of the five processes (page, Safari's service worker, the appex, the app agent, Safari itself) dies at any time;
- two browsers want the same device;
- a hostile or buggy page, or a compromised extension, sends anything at all.

It also re-measures Safari's native-messaging rate cap (ADR 0006), because the 10 messages/s budget bounded small command/response protocols such as esptool's.

The priorities are unchanged: secure and privacy-preserving first, then robust, then fast.

## Decisions

### Device loss

When IOKit reports a device's removal, or its descriptor fails fatally (EOF, `ENXIO`), the app:
- releases the descriptor and its exclusive hold immediately, so another program can take the replugged device;
- first moves any bytes the kernel still held into the stream;
- keeps the stream until the page closes the port.

What the page then sees:
- reads return the salvaged bytes, then `NetworkError` (fatal, as the spec requires for a lost device);
- every other request on the port is `NetworkError`;
- `port.close` succeeds;
- `serial.watch` reports the disconnect.

Earlier, the descriptor stayed open until the page closed the port or the idle sweep closed it. A page that never closed kept the device busy for 5 minutes.

A stream or port the app no longer has is now `NetworkError`, not `InvalidStateError`. That covers the idle sweep, a browser that quit, and an app restart. Pages end their streams instead of retrying something that cannot come back.

### Process failure and the kill matrix

The app attributes each stream to the XPC client that last used it: the appex process (the peer's pid). When Safari or Safari Technology Preview terminates, the app closes the streams of every client that is no longer running, checking right away and again after 1 s and 3 s. An appex crash alone does not close anything, because Safari respawns the appex and the page carries on.

The page side covers pages that disappear without a `pagehide`:
- The background tracks content-script connections by tab and frame.
- Safari never disconnects the `runtime.Port` of a page whose web process crashed (measured: the port was still connected after 60 s). So when a navigation starts in a tab, the background sends that tab's pages `ports.query`. A page that holds ports and does not answer `ports.held` within 2 s is treated as gone, and its ports close.
- Same-document navigations (`pushState`, fragment changes) keep their ports, because the live page answers.
- A closed tab releases its pages.
- A new connection from the same frame releases the frame's previous page: a document opens a second port only after its first one disconnected.
- Alternative considered: closing a tab's ports on every navigation without asking. That is simpler, but it would close a single-page app's ports on each `pushState`.

Expected and observed behavior when each process is killed at each lifecycle stage, on the CP2102 board:
- The agent rows are automated: `scripts/bridge-client.sh matrix <origin> usbserial`, a signed stand-in appex driving the installed agent.
- The browser rows were run in Safari 27 through AppleScript (`do JavaScript`) against `test-harness/esptool.html`, with a page talking to the MicroPython REPL.

| Process killed | Stage | Expected | Observed |
| --- | --- | --- | --- |
| App agent | idle | next request respawns the agent and succeeds | ok in 134 ms |
| App agent | idle, killed again within 10 s of its respawn | the request waits out launchd's respawn throttle (up to 10 s), then succeeds | ok after 8.2 s |
| App agent | chooser open | popup view ends (`InvalidStateError`), page's re-poll stays pending, popup can reopen, no grant | as expected |
| App agent | port open, idle | reads `NetworkError`; close ok; a session grant is gone (reopen `NotFoundError`); a remembered grant survives (reopen ok) | as expected for both |
| App agent | mid-transfer | in-flight call ends `NetworkError`; device released; close and reopen work | `NetworkError` 0.4 s after the kill; reopen and REPL ok. In the Safari page, the write failed at once; the read failed 0.4 s later in one run and 11 s later in another (the held read's reply was lost along with the agent and ended at the background's retry) |
| App agent | mid-chooser-grant (after select, before the page collects the answer) | re-poll pending (the answer died with the agent); a remembered grant is on disk and `getPorts` shows it; a session grant is gone | as expected for both |
| Appex | mid-transfer | Safari respawns the appex and the background resends; the page sees nothing | no error; the REPL conversation continued |
| Safari service worker | mid-transfer (worker's web process killed) | the content script reconnects and declares `ports.held`; the page sees nothing; closing the tab still releases the device | no error; released 153 ms after the tab closed |
| Safari | port open (quit) | ports close promptly | released 636 ms after quit |
| Safari | port open (SIGKILL) | ports close promptly (the app sees Safari terminate, and the appex pid is dead) | released 148 ms after the kill |
| Tab | port open (closed) | `pagehide` closes the port | released 151 ms after the close |
| Tab | port open (web process crashed) | the reload's navigation probes the page; it does not answer; its ports close | released 2.6 s after the crash |

Combinations not run individually, with the reason each is covered:
- Appex, worker or Safari killed while the chooser is open, or mid-grant: the chooser lives in the app (ADR 0011), and the page's held `requestPort` re-polls through whatever process comes back. The app closes the pending request when nobody has re-polled for 45 s.
- Appex or worker killed while idle: nothing is in flight.

### Exclusive access across browsers

Tested with Safari 27 and Safari Technology Preview on one CP2102, using two origins (`localhost:8765` and `127.0.0.1:8765`) that each hold a grant.
- Both browsers load the same extension: there is one pluginkit appex registration, and STP has its own enable switch.
- Grants live in the app per origin, so a grant made in one browser applies in the other. That matches the model: the user grants a site, not a browser.
- STP was driven by a harness page that runs itself and posts its result (`test-harness/exclusive.html`), because STP's "Allow JavaScript from Apple Events" is off.

| Holder | Opener | Result at the opener |
| --- | --- | --- |
| Safari, `localhost` | STP, `127.0.0.1` (other origin) | `NetworkError` "/dev/cu.usbserial-0001 is already open" (`EBUSY`), 4 ms |
| Safari, `localhost` | STP, `localhost` (same origin, same grant) | `NetworkError` "port is already open" (the app's `InvalidStateError`, which `open()` reports as `NetworkError`), 3 ms |
| STP, `127.0.0.1`, REPL running (65 exchanges in 20 s) | Safari, `localhost` | `NetworkError` "…is already open" |
| STP, `127.0.0.1` | Safari, `127.0.0.1` | `NetworkError` "port is already open" |
| none (after the holder closed) | Safari, both origins | opened and closed at once |

- In each case the holder's conversation carried on undisturbed, and nothing was left holding the device.
- Earlier, a second signed XPC client (`scripts/bridge-client`) stood in for the second browser, with the same results.
- A non-browser program holding the device with `TIOCEXCL` also gives `NetworkError`.
- In the PTY suite, 20 racing opens produce exactly one winner and no deadlock.

Two traps met while running this:
- **Session restore reruns harness pages.** STP's session restore reloaded old `?auto` harness tabs, which reran and contended for the port. Auto-run now requires a launch timestamp under 30 s old.
- **The in-flight quota is fatal to sibling tabs.** When a site exceeds its 128-request quota, the refused request fails as `InvalidStateError`. If that request was a sibling tab's read, its stream ends. Other sites are unaffected, as the quota intends. Making that refusal retryable backpressure rather than a fatal error is follow-up work.

### Per-site quotas (native)

Quotas are keyed by **site**: the origin's registrable domain under the Public Suffix List. It is vendored at a pinned commit in `third_party/psl`, regenerated by `sync.sh`, and checked against the list's own test vectors. Without site keys, `a.example.com` and `b.example.com` could each take a full quota. Without the PSL, `user1.github.io` and `user2.github.io` would share one.

Hosts that have no registrable domain (IP addresses, `localhost`, single labels) are their own site. If the list cannot be loaded, every host is its own site, the pre-M5 behavior. That fails toward smaller groups, never toward one site starving another.

| Quota | Per site | Total |
| --- | --- | --- |
| Open serial ports | 16 | 64 |
| Loopback (test) streams | 4 | 16 |
| Requests in flight (held ones included) | 128 | none (sum of sites) |

- Loopback streams need no grant and are reachable by any page, so they are counted apart. Otherwise grant-less loopbacks could fill the slots real ports need.
- The in-flight cap stops one site from parking enough held requests to tie up the app's executor. In the test, 128 held `serial.watch` calls from a noisy site do not delay a quiet site, which is answered in under 100 ms.

### Fair native rate (extension)

Safari's budget is spent before the app sees a message, so fairness lives where messages are scheduled: the background's token bucket.
- It is a start-time fair queue keyed by site, using the same PSL, mirrored in TypeScript.
- The extension's own traffic (hello, popup) is one more key.
- A site sending one request at a time cannot jump ahead of another site's backlog, and a busy site delays another site's next message by at most one of its own.
- The app does not rate-limit by origin. A compromised extension can claim any origin, and rejecting messages would only turn congestion into errors. The native quotas above bound resources, not rate.

### Message budget: 10/s raised to 20/s

Methodology:
- A dev-only probe (`__webserialDev.probe`, `extension/src/background/probe.ts`) drives the native leg directly at a fixed offered rate, without the token bucket and without retries, so it sees Safari's losses.
- Each run sends `echo` requests with 4 KiB payloads for 30 to 120 s, optionally keeping up to 4 loopback reads held for 20 s throughout.
- It records answered and lost requests (no reply within 5 s), latency percentiles, and whether the native port had to be reopened.
- Runs were 15 to 30 s apart, on Safari 27, macOS 27.0.1.

| Offered | Duration | Held | Lost | p50 / p99 |
| --- | --- | --- | --- | --- |
| 10/s | 30 s | 0 | 0 | 8 / 12 ms |
| 15/s | 30 s | 0 | 0 | 8 / 12 ms |
| 20/s | 30 s / 120 s | 0 | 0 / 0 | 9 / 13 ms |
| 25/s | 90 s | 0 | 0 | 10 / 15 ms |
| 15, 20, 25/s | 60 s each | 4 | 0 | 7-8 / 10-11 ms |
| 30/s | 30 s | 0 | 25 of 900 | 12 / 16 ms |
| 45/s | 30 s | 0 | 444 of 1350 | |
| 60/s | 30 s | 0 | 894 of 1800 | |
| burst 40 / 80 / 150 | at once | 0 | 0 | |

- Above ~30/s, Safari answers about 30 per second and silently drops the rest. It no longer recycles the native port, as it did in M0 (ADR 0006).
- Held requests do not count against the rate.
- Bursts of 150 are absorbed.
- The bucket is now 20/s with bursts of 30. That keeps a third of the measured headroom in reserve, for other extensions' traffic in the same Safari and for variation between Safari versions. ADR 0006's mechanisms (sequence ids, timeouts, idempotent resends) remain the safety net.
- An earlier run that also hammered a missing stream with failed reads lost requests at ~24/s overall. That is a reminder that the limit is approximate.

esptool-js over the CP2102 at 921600 baud passed 5 of 5 full flash and verify runs:
- Chip sync took 3.0-3.2 s, down from 4.9 s; the command exchanges now take 16-24 ms instead of ~100 ms.
- The write phase is unchanged: 27.8 s for 1.17 MB compressed, ~42 KB/s. Each 16 KiB block takes ~380 ms from write to acknowledgement, against ~180 ms on the wire.
- So flashing is no longer bound by the message budget. The remaining time per block is split between the board's flash write and the bridge's per-exchange latency.
- A longer hold for a write's attached read (500 ms instead of 150 ms) made sync fail: the next write waits behind it. So that knob stays as it is.
- Separating the board's own time from the bridge's needs a native esptool baseline on the same board. That is follow-up work, not a budget question.
- Amended in M6 (`docs/performance.md`):
  - Native esptool writes the same image in 16.8 s.
  - The extra ~160 ms per block was the transmit pump sending each block's first 255-byte slice alone, ahead of the rest.
  - With that fixed, the write phase takes 16.0 s and sync 2.7-3.0 s.

### Native fuzzing

Two layers, both seeded and reproducible.

**JSON bridge.** `swift test --filter Fuzz` runs a structured fuzzer over `BridgeService.handle` (`app/SerialCore/Tests/BridgeTests/FuzzTests.swift`):
- It uses SplitMix64 with the default seeds 1, 0x5EED and 20261125 and 1500 iterations each. `WEBSERIAL_FUZZ_SEED` and `WEBSERIAL_FUZZ_ITERATIONS` select others; seeds 7, 1234567, 987654321 and 42424242 passed at 20000 iterations.
- It generates valid requests and mutates them:
  - type confusion;
  - huge, negative, fractional and overflowing numbers (`1e999`, `UInt64.max`, `Int.min`, 2^32 baud);
  - invalid UTF-8 and lone surrogates;
  - malformed and non-canonical base64;
  - duplicate keys;
  - nesting up to 100k deep;
  - truncation;
  - replayed and out-of-order ids and offsets;
  - credit overflow;
  - foreign session tokens and port handles;
  - raw garbage.
- A model-based test drives offsets and credit against a reference model.
- The oracle checks every reply:
  - it is valid JSON with the right version and the request's id, or id 0 when unreadable;
  - every error carries a typed name;
  - messages are at most 500 UTF-16 units, and error replies under 2 KiB;
  - each call returns within 5 s;
  - no reply leaks a victim origin's port handle, device path, device names or data;
  - the victim's grant and open port still work afterwards.
- Popup (`ui.*`) requests are fuzzed for robustness only: revoking grants is their job (ADR 0011).

**XPC message shape.** `scripts/bridge-client.sh fuzz-xpc <seed> <n>` targets the installed agent. It sends:
- the right selector with the wrong argument types (NSString, NSDictionary, NSArray, NSNumber, nil);
- a reply block of the wrong type;
- no reply block;
- an unknown selector;
- 64 MiB and 256 MiB payloads;
- 200 concurrent connections;
- seeded raw libxpc dictionaries with NSXPC's own keys and random values;
- mutated JSON.

NSXPC rejects the shape errors before the endpoint, which drops that connection. The JSON reaches the bridge and gets typed errors. Seed 20261125 with 2000 iterations: the agent survived everything with no respawn, and afterwards held 24 descriptors and 48 MB resident, its idle footprint.

Findings, all fixed:
- **Duplicate JSON keys.** `JSONSerialization` keeps the first of two equal keys and JavaScript keeps the last, so the extension and the app could read the same message differently. Duplicates are now rejected (`DataError`) by a byte-level scanner run after parsing (`Validation.swift`, with a differential test against a reference model).
- **Grapheme-cluster truncation.** Reply strings were truncated with `prefix(500)` (grapheme clusters). One cluster of 5000 combining marks counts as one "character", so an error could exceed the extension's 1000-unit limit and the reply was dropped. Truncation is now by UTF-16 units at a scalar boundary.
- **Appex relay errors used protocol v1.** The extension drops replies of another version, so "app unavailable" became a timeout instead of a typed `NetworkError`. The appex now echoes the request's `v`.
- **Loopback streams could exhaust port slots.** They shared the 16-per-origin stream limit. They now have their own quotas (above).
- **HUPCL was inherited.** A device left with `HUPCL` cleared by another program would keep DTR asserted across close, breaking the 1200-baud touch. It is now set explicitly (below).

### 1200-baud touch reset

The Arduino touch is: open at 1200 baud, close (the close drops DTR), reopen at the working rate; the board's bootloader watches for exactly that.

What is verified:
- **PTY suite.** The kernel speed really is 1200, then 115200, and `HUPCL` is set even when the device was left without it. The close replies only after the descriptor is gone. Each step takes under 250 ms.
- **CP2102 (`scripts/bridge-client.sh touch`).** Open at 1200 takes 72-77 ms, close 110 ms, reopen at 115200 73-82 ms. At 1200 the 115200 REPL does not understand the line, which proves the rate is applied on the wire. After the touch the REPL answers again. The ESP32 ignores the touch, as expected.

- **M6 re-run (2026-11-25), the same five-round check:** open at 1200 took 72-74 ms, close 109-110 ms, reopen 71-74 ms. Every round showed the rate applied and the REPL answering afterwards.

What still needs a real Arduino (an ATmega32U4 or SAMD board, Leonardo or Zero class):
- that the bootloader starts;
- that the board re-enumerates with a new product ID and a new `/dev/cu.usbmodem*` path within the bootloader's ~8 s window;
- that the page then sees a `disconnect` for the sketch's port and a `connect` for the bootloader's;
- that a tool such as arduino-cli's web uploader finishes within that window at the current message budget.

The CP2102 cannot show this, because it does not re-enumerate.

## Consequences

- Protocol v6 (`docs/protocol.md`):
  - `NetworkError` for gone streams and ports;
  - duplicate-key rejection;
  - per-site quotas;
  - `ports.held` and `ports.query`;
  - fair pacing and the 20/s budget.
- Test tooling:
  - `scripts/bridge-client.sh` builds a signed stand-in appex. It shares its build with `xpc-peer-test.sh` through `scripts/lib/appex-client.sh` and needs the installed app.
  - The dev-only `probe` and `ballast` hooks exist only in `WEBSERIAL_DEV=1` builds. Release bundles drop them (esbuild `minifySyntax` eliminates the `__WEBSERIAL_DEV__` branches).
- Physical unplug mid-transfer in Safari, CP2102 (2026-11-25):
  - the page got the `disconnect` event and the fatal `NetworkError` "device disconnected" in the same millisecond, 0.7 s after the last byte;
  - the agent (the same process throughout) then held no descriptor for the device, 23 in all, its idle count;
  - another origin could open the replugged device at once.
- A lost port stays open in the app until its page closes it, so the same origin cannot reopen it from another tab meanwhile. That is the spec's model: the page must `close()`. A page that never closes keeps the grant busy, because its keepalives also keep the idle sweep away. The device itself is free.
- Still manual: the real-Arduino touch-reset checks above.
