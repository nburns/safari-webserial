# ADR 0008: SerialCore I/O model, receive errors, buffering and device identity

Status: accepted (2026-11-24)

## Context

M2 builds the native serial engine (`app/SerialCore`, target `SerialCore`) that the Bridge will serve to pages in M3/M4. It has to honor Web Serial semantics (non-fatal break/parity/framing/overrun errors at their position in the stream, fatal disconnect, exclusive access, reopen with new settings), survive the bridge's 10-100 ms round trips (ADR 0006, ADR 0007), and stay testable without hardware. Verified on macOS 27.0.1 against socat PTY pairs and a CP2102 adapter with an ESP32 board.

## Decisions

**Concurrency.** `SerialPort` is a class whose state is confined to one serial dispatch queue; public methods are `async` and hop onto it. Reads come from a `DispatchSourceRead`, writes go out through a `DispatchSourceWrite` (resumed only on `EAGAIN`), and blocking calls (`tcdrain`, `close`) run on a second queue so they never stall I/O. An actor with a `DispatchSerialQueue` executor was rejected: dispatch-source handlers would need `assumeIsolated`, whose check relies on runtime support newer than the macOS 14 deployment target. Errors are typed (`SerialError`), with `Kind` raw values equal to the Web Serial error names so the Bridge maps them 1:1. OS failures to open, configure or signal are `NetworkError` (spec); the errno is kept in `posixCode`.

**Exclusive access.** `open(O_EXLOCK | O_NONBLOCK | O_NOCTTY)` takes a flock atomically, then `TIOCEXCL` makes the driver refuse every other opener, including tools that ignore flock (`screen`, `cu`). On the CP2102 a second open fails with `EBUSY` (TIOCEXCL is checked first); on PTYs, which ignore TIOCEXCL, the flock gives `EWOULDBLOCK`. Both are `NetworkError`, as in Chrome. Close releases both, so reopening at another baud rate is close + open.

**Line settings.** Raw mode, `CREAD | CLOCAL`, data bits, stop bits, parity and `CRTSCTS` from the options. `VMIN = 1, VTIME = 0`: with `O_NONBLOCK` an empty read is then `EAGAIN`, so a 0-byte read unambiguously means the device hung up (with `VMIN = 0` it would mean "no data"). Rates outside the Darwin termios table are set with `IOSSIOSPEED` after `tcsetattr` (which resets it). 250000, 921600 and 1500000 baud were accepted by the CP2102. `HUPCL` is left at the driver default.

**Receive errors in-band.** `PARMRK | INPCK` with `IGNPAR`, `IGNBRK`, `BRKINT`, `ISTRIP` clear: the tty layer marks a break as `\377 \0 \0`, a parity or framing error as `\377 \0 X`, and escapes a data byte `0xFF` as `\377 \377` (4.4BSD only escapes with `INPCK` set, hence `INPCK` even without parity). `ReceiveDecoder` undoes this across read boundaries. A marked character becomes `ParityError` when parity is enabled and `FramingError` otherwise (the tty layer marks both the same way); the character itself is dropped, as in Chrome. All 256 byte values, including the marker sequences as data, round-trip through a PTY.

**Receive buffer and overrun.** Received bytes are buffered in the app (`Configuration.receiveCapacity`, default 1 MiB) until read, with errors kept as marks at their byte position: a read returns bytes up to a mark, the next read throws it once, later reads continue. This buffer is not Web Serial's `bufferSize` (default 255), which sizes the page-side streams in M4: the app buffer has to cover bridge round trips, and 1 MiB is ~11 s at 921600 baud. When it is full:

- with `flowControl: "hardware"`, the read source is suspended so the driver deasserts RTS: lossless backpressure (verified: 256 KiB through a 1 KiB buffer);
- without flow control, the app keeps reading, drops what does not fit, and records one `BufferOverrunError` at the point of loss. Suspending instead would make the kernel drop data silently, which macOS gives no way to detect.

**Disconnect.** A 0-byte read or a read/write error is fatal: sources are cancelled, pending writes and drains fail, bytes received before it stay readable, then every read and write throws `NetworkError`. The descriptor (and the exclusive hold) stays until `close()`, as the spec keeps the port open until the page closes it.

**Writes.** `write` resolves once its bytes are in the kernel; `drain` waits for queued writes and then `tcdrain`. Queued, unsent bytes are capped (`maxPendingWriteBytes`, 16 MiB); the Bridge's credit keeps it far below that. `close()` discards output (`tcflush`) to unblock a drain and ends pending operations with `AbortError`.

**App Nap.** One process-wide `ProcessInfo.beginActivity([.userInitiatedAllowingIdleSystemSleep, .latencyCritical])` is held while any port is open, so read wake-ups are not coalesced (ADR 0007 measured 5-6% timer leeway on the launchd-spawned app). Idle system sleep stays allowed: a page can hold a port open indefinitely, and keeping the Mac awake for an idle tab would be a surprising side effect. Tradeoff: a long unattended capture can be interrupted by idle sleep, as it would be in any other app.

**Device identity.** Enumeration matches `IOSerialBSDClient` and uses its callout path (`/dev/cu.*`). USB data comes from the nearest `IOUSBHostInterface` (interface number) and `IOUSBHostDevice` (VID, PID, serial number, strings, `locationID`) found by walking up the service plane by class, never from any ancestor that happens to carry `idVendor`. The identity used for grants (`DeviceIdentity`) is:

1. `(VID, PID, serial number, interface)` when the device has a non-empty serial number: stable across replug into any port. Interface separates the ports of multi-port chips (FT2232) that share one serial number.
2. Otherwise `(VID, PID, locationID, interface)`: stable only while replugged into the same physical USB port. Moving it makes a new device; two identical serial-less devices swapped between ports swap identities.
3. Non-USB ports (Bluetooth, debug console): the callout path.

Vendors that burn one serial number into every unit (the attached CP2102 reports `0001`) make such devices indistinguishable to grants, as they are in Chrome. Identity and device lists stay native; pages only ever see VID/PID through `getInfo()`.

**Hotplug.** `DeviceMonitor` arms IOKit first-match and terminated notifications on a dispatch queue. Devices present at start form the snapshot; later changes are events. A terminated entry has lost its parents, so it is looked up by the registry entry ID recorded at match time.

## Testing

- `swift test` runs unit tests (decoder, buffer, termios flags, ioctl numbers, identity) and an integration suite over `socat` PTY pairs: data both ways, all byte values, 1 MiB transfers through write backpressure, exclusivity and reopen with new settings, timeouts, superseded and cancelled reads, overrun marks, hardware-flow backpressure, disconnect after buffered bytes, discard, close semantics, and the App Nap assertion. PTYs have no modem lines and reject `IOSSIOSPEED` (`ENOTTY`); those tests assert the clean failure, and a fake ioctl layer checks the signal and custom-speed mapping. CI installs socat and fails if the suite would be skipped.
- `scripts/hardware-test.sh /dev/cu.<device> [--loopback] [--esp32] [--replug]` runs the hardware suite: USB descriptor and identity, exclusivity against non-flock openers, signals and break, custom rates, plus optional TX/RX loopback, ESP32 reset-and-boot-log, and an interactive replug check of hotplug events and identity.

## Consequences

- The Bridge (M3/M4) consumes `SerialPort` by pulling `read(maxBytes:timeout:)` into its offset-addressed streams; a thrown non-fatal error becomes a stream error at that offset and reading continues on the page's next readable stream.
- `bufferSize` stays a page-side concern; the app reports overruns only when its own, much larger buffer overflows.
- Callers must `close()` ports; an open port keeps itself alive.
