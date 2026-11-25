// Test client that stands in for the appex (and, above it, the background and the popup) on the app's XPC
// service: drives the installed agent for the M5 robustness checks (ADR 0013). Built and signed with the
// appex identifier by scripts/bridge-client.sh, which is the only way past the listener's code-signing
// requirement (ADR 0004). Test tooling; never shipped.
//
//   bridge-client <service> hello
//   bridge-client <service> raw <type> <origin or -> <json body>
//   bridge-client <service> grant <origin> <device-substring> [remember]   prints the port handle
//   bridge-client <service> revoke-origin <origin>
//   bridge-client <service> hold <origin> <port> <seconds>                  opens, exchanges with the REPL, closes
//   bridge-client <service> try-open <origin> <port>                        prints "opened" or the error name
//   bridge-client <service> touch <origin> <port> [rounds]                  1200-baud touch timing
//   bridge-client <service> matrix <origin> <device-substring>              agent kill-and-reconnect matrix
//   bridge-client <service> fuzz-xpc <seed> <iterations>                     XPC message-shape fuzzing
//   bridge-client <service> churn <calls> [calls-per-connection]            heap census across many calls (ADR 0014)
import Darwin
import Foundation

let protocolVersion = 7

// MARK: Plumbing

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[\(String(format: "%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))] \(message)\n".utf8))
}

/// The JSON reply of one request: a result body or an error name.
struct Reply: CustomStringConvertible, @unchecked Sendable {
    let object: [String: Any]
    var body: [String: Any]? { object["body"] as? [String: Any] }
    var error: String? { (object["error"] as? [String: Any])?["name"] as? String }
    var message: String { (object["error"] as? [String: Any])?["message"] as? String ?? "" }
    var description: String { error.map { "\($0): \(message)" } ?? "ok \(body ?? [:])" }
}

/// One NSXPCConnection at a time, re-made after an error, with the appex's resend-once policy
/// (SafariWebExtensionHandler): an XPC failure is retried once 250 ms later over a fresh connection; a second
/// failure is a relay NetworkError, as the extension would see it.
final class Link: @unchecked Sendable {
    let service: String
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var nextID = 1

    init(service: String) {
        self.service = service
    }

    private func current() -> NSXPCConnection {
        lock.withLock {
            if let connection { return connection }
            let c = NSXPCConnection(machServiceName: service, options: [])
            c.remoteObjectInterface = NSXPCInterface(with: BridgeXPC.self)
            c.resume()
            connection = c
            return c
        }
    }

    private func drop(_ c: NSXPCConnection) {
        lock.withLock { if connection === c { connection = nil } }
        c.invalidate()
    }

    func id() -> Int { lock.withLock { defer { nextID += 1 }; return nextID } }

    private func attempt(_ data: Data) async -> Result<Data, Failure> {
        let c = current()
        return await withCheckedContinuation { (k: CheckedContinuation<Result<Data, Failure>, Never>) in
            let once = Once(k)
            let proxy = c.remoteObjectProxyWithErrorHandler { error in
                self.drop(c)
                once.resume(.failure(Failure("xpc: \((error as NSError).code)")))
            }
            guard let bridge = proxy as? BridgeXPC else {
                once.resume(.failure(Failure("no proxy")))
                return
            }
            bridge.handle(data) { once.resume(.success($0)) }
        }
    }

    func send(_ type: String, origin: String?, _ body: [String: Any]) async -> Reply {
        let id = id()
        var object: [String: Any] = ["v": protocolVersion, "id": id, "type": type, "body": body]
        if let origin { object["origin"] = origin }
        let data = try! JSONSerialization.data(withJSONObject: object)
        var result = await attempt(data)
        if case .failure = result {
            try? await Task.sleep(for: .milliseconds(250))
            result = await attempt(data)
        }
        switch result {
        case let .success(raw):
            guard let reply = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                return Reply(object: ["error": ["name": "DataError", "message": "unparseable reply"]])
            }
            return Reply(object: reply)
        case let .failure(f):
            return Reply(object: ["error": ["name": "NetworkError", "message": "relay: \(f.description)"]])
        }
    }

    func reset() {
        lock.withLock {
            connection?.invalidate()
            connection = nil
        }
    }
}

final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    func resume(_ value: T) {
        let c = lock.withLock { () -> CheckedContinuation<T, Never>? in
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: value)
    }
}

func run(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(filePath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    p.waitUntilExit()
    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

/// The launchd agent's pid, if it runs.
func agentPID() -> Int32? {
    run("/usr/bin/pgrep", ["-x", "WebSerial"]).split(separator: "\n").first.flatMap { Int32($0) }
}

/// How long the agent has been running, from ps.
func agentUptime(_ pid: Int32) -> Double? {
    let etime = run("/bin/ps", ["-o", "etime=", "-p", String(pid)]).trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = etime.split(whereSeparator: { $0 == ":" || $0 == "-" }).compactMap { Double($0) }
    guard !parts.isEmpty else { return nil }
    return parts.reversed().enumerated().reduce(0) { $0 + $1.element * [1, 60, 3600, 86400][min($1.offset, 3)] }
}

/// Which processes hold `path` open (lsof), to prove a device was released.
func holders(_ path: String) -> [String] {
    run("/usr/sbin/lsof", ["-Fc", "--", path]).split(separator: "\n").filter { $0.hasPrefix("c") }.map { String($0.dropFirst()) }
}

func hex() -> String { (0..<4).map { _ in String(format: "%08x", UInt32.random(in: .min ... .max)) }.joined() }

func options() -> [String: Any] { ["dataBits": 8, "stopBits": 1, "parity": "none", "flowControl": "none"] }

// MARK: Page and popup actions

/// requestPort from `origin`, answered at the popup like a user picking the device whose name or detail
/// contains `device`.
func grant(_ link: Link, origin: String, device: String, remember: Bool) async throws -> String {
    let request = hex()
    let poll = Task { () -> Reply in
        while true {
            let r = await link.send("serial.requestPort", origin: origin, ["request": request, "filters": [], "waitMs": 1000])
            if r.error != nil || r.body?["status"] as? String == "granted" { return r }
        }
    }
    var session: String?
    var entry: String?
    for _ in 0..<50 where session == nil {
        let opened = await link.send("ui.chooser.open", origin: nil, ["origin": origin])
        if let body = opened.body {
            session = body["session"] as? String
            let devices = body["devices"] as? [[String: Any]] ?? []
            entry = devices.first { ($0["name"] as? String ?? "").contains(device) || ($0["detail"] as? String ?? "").contains(device) }?["device"] as? String
        } else {
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    guard let session, let entry else {
        poll.cancel()
        throw Failure("no chooser, or no device matching \(device)")
    }
    try await Task.sleep(for: .milliseconds(600)) // input guard
    let selected = await link.send("ui.chooser.select", origin: nil, ["session": session, "device": entry, "remember": remember])
    if let e = selected.error { throw Failure("select: \(e) \(selected.message)") }
    let result = await poll.value
    guard let port = result.body?["port"] as? String else { throw Failure("requestPort: \(result)") }
    return port
}

func open(_ link: Link, origin: String, port: String, stream: String, baud: Int = 115_200) async -> Reply {
    var body = options()
    body["port"] = port
    body["stream"] = stream
    body["baudRate"] = baud
    return await link.send("port.open", origin: origin, body)
}

/// Writes `text` and reads until `expect` shows up (MicroPython REPL on the ESP32), or the deadline.
func exchange(_ link: Link, origin: String, stream: String, text: String, expect: String, tx: inout Int, rx: inout Int, timeout: Duration = .seconds(3)) async -> Reply? {
    let data = Data(text.utf8)
    let w = await link.send("stream.write", origin: origin, ["stream": stream, "offset": tx, "data": data.base64EncodedString(), "waitMs": 0])
    if w.error != nil { return w }
    tx += data.count
    var seen = ""
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        let r = await link.send("stream.read", origin: origin, ["stream": stream, "offset": rx, "maxBytes": 4096, "waitMs": 500])
        if r.error != nil { return r }
        let bytes = Data(base64Encoded: r.body?["data"] as? String ?? "") ?? Data()
        rx += bytes.count
        seen += String(decoding: bytes, as: UTF8.self)
        if seen.contains(expect) { return nil }
    }
    return Reply(object: ["error": ["name": "TimeoutError", "message": "no \(expect.debugDescription) in \(seen.suffix(80).debugDescription)"]])
}

// MARK: Commands

func hold(_ link: Link, origin: String, port: String, seconds: Double) async -> Int32 {
    let stream = hex()
    let opened = await open(link, origin: origin, port: port, stream: stream)
    if let e = opened.error {
        print("open: \(e)")
        return 1
    }
    print("opened")
    fflush(stdout)
    var tx = 0
    var rx = 0
    let end = ContinuousClock.now + .seconds(seconds)
    var exchanges = 0
    while ContinuousClock.now < end {
        if let failed = await exchange(link, origin: origin, stream: stream, text: "\r\n", expect: ">>> ", tx: &tx, rx: &rx) {
            print("exchange failed: \(failed)")
            return 1
        }
        exchanges += 1
        try? await Task.sleep(for: .milliseconds(200))
    }
    let closed = await link.send("port.close", origin: origin, ["port": port])
    print("closed after \(exchanges) exchanges: \(closed.error ?? "ok")")
    return closed.error == nil ? 0 : 1
}

func touch(_ link: Link, origin: String, port: String, rounds: Int) async -> Int32 {
    let clock = ContinuousClock()
    var worst: [String: Duration] = [:]
    for round in 0..<rounds {
        let t0 = clock.now
        let touchStream = hex()
        let a = await open(link, origin: origin, port: port, stream: touchStream, baud: 1200)
        let t1 = clock.now
        let signals = await link.send("port.getSignals", origin: origin, ["port": port])
        // Proof the UART really runs at 1200: the 115200 REPL must not be understood.
        var tx1200 = 0
        var rx1200 = 0
        let at1200 = await exchange(link, origin: origin, stream: touchStream, text: "\r\n", expect: ">>> ", tx: &tx1200, rx: &rx1200, timeout: .milliseconds(600))
        let t1b = clock.now
        let c = await link.send("port.close", origin: origin, ["port": port])
        let t2 = clock.now
        let garbled = at1200?.error == "TimeoutError"
        let stream = hex()
        let b = await open(link, origin: origin, port: port, stream: stream)
        let t3 = clock.now
        var tx = 0
        var rx = 0
        // The ESP32 is not an Arduino: it ignores the touch, so the REPL must still answer at 115200.
        let alive = await exchange(link, origin: origin, stream: stream, text: "\r\n", expect: ">>> ", tx: &tx, rx: &rx)
        _ = await link.send("port.close", origin: origin, ["port": port])
        for (name, d) in [("open@1200", t1 - t0), ("close", t2 - t1b), ("reopen@115200", t3 - t2), ("touch total", t3 - t0)] {
            worst[name] = max(worst[name] ?? .zero, d)
        }
        print("round \(round): open@1200 \(a.error ?? "ok") \(ms(t1 - t0)) ms, signals \(signals.body ?? [:]), REPL at 1200 \(garbled ? "not understood (rate applied)" : "ANSWERED"), close \(c.error ?? "ok") \(ms(t2 - t1b)) ms, reopen \(b.error ?? "ok") \(ms(t3 - t2)) ms, repl \(alive.map(\.description) ?? "ok")")
        if a.error != nil || c.error != nil || b.error != nil || alive != nil || !garbled { return 1 }
    }
    print("worst: " + worst.sorted { $0.key < $1.key }.map { "\($0.key) \(ms($0.value)) ms" }.joined(separator: ", "))
    return 0
}

func ms(_ d: Duration) -> Int { Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000) }

// MARK: Kill matrix (agent)

struct Row {
    let stage: String
    let expected: String
    var observed: String
    var pass: Bool
}

func killAgent() async throws -> (pid: Int32, uptime: Double) {
    guard let pid = agentPID() else { throw Failure("agent not running") }
    let up = agentUptime(pid) ?? -1
    kill(pid, SIGKILL)
    for _ in 0..<100 where agentPID() == pid { try await Task.sleep(for: .milliseconds(20)) }
    return (pid, up)
}

/// launchd throttles respawns of a job that ran under 10 s (ADR 0003); stages wait that out first so each
/// measures recovery, not the throttle (measured separately).
func settle(_ link: Link) async throws {
    _ = await link.send("hello", origin: nil, ["maxChunkBytes": 1 << 20])
    if let pid = agentPID(), let up = agentUptime(pid), up < 11 { try await Task.sleep(for: .seconds(11 - up)) }
}

func matrix(_ link: Link, origin: String, device: String) async throws -> Int32 {
    var rows: [Row] = []
    let clock = ContinuousClock()

    // Idle.
    try await settle(link)
    var killed = try await killAgent()
    var t0 = clock.now
    var r = await link.send("hello", origin: nil, ["maxChunkBytes": 1 << 20])
    rows.append(Row(stage: "idle (agent up \(Int(killed.uptime)) s)", expected: "next request respawns the agent and succeeds",
                    observed: "\(r.error ?? "ok") in \(ms(clock.now - t0)) ms", pass: r.error == nil))

    // Throttle: killed again right after its respawn.
    killed = try await killAgent()
    t0 = clock.now
    r = await link.send("hello", origin: nil, ["maxChunkBytes": 1 << 20])
    let firstAfterThrottle = "\(r.error ?? "ok") in \(ms(clock.now - t0)) ms"
    var recovered: Duration?
    for _ in 0..<40 where r.error != nil {
        try await Task.sleep(for: .milliseconds(500))
        r = await link.send("hello", origin: nil, ["maxChunkBytes": 1 << 20])
        if r.error == nil { recovered = clock.now - t0 }
    }
    let throttled = clock.now - t0
    rows.append(Row(stage: "idle, killed again within 10 s of respawn", expected: "the request waits out launchd's respawn throttle (up to 10 s), then succeeds",
                    observed: "first \(firstAfterThrottle); ok after \(recovered.map { "\(ms($0)) ms" } ?? "first try")", pass: r.error == nil && throttled < .seconds(12)))

    // Chooser open.
    try await settle(link)
    let request = hex()
    var pending = await link.send("serial.requestPort", origin: origin, ["request": request, "filters": [], "waitMs": 0])
    let view = await link.send("ui.chooser.open", origin: nil, ["origin": origin])
    _ = try await killAgent()
    let poll = await link.send("ui.chooser.poll", origin: nil, ["session": view.body?["session"] as? String ?? hex()])
    pending = await link.send("serial.requestPort", origin: origin, ["request": request, "filters": [], "waitMs": 0])
    let reopened = await link.send("ui.chooser.open", origin: nil, ["origin": origin])
    let grantsAfter = (await link.send("ui.state", origin: nil, [:])).body?["grants"] as? [[String: Any]] ?? []
    let leaked = grantsAfter.contains { $0["origin"] as? String == origin }
    if let s = reopened.body?["session"] as? String { _ = await link.send("ui.chooser.cancel", origin: nil, ["session": s]) }
    rows.append(Row(stage: "chooser open", expected: "popup view ends (InvalidStateError); page re-poll stays pending; popup can reopen; no grant",
                    observed: "poll \(poll.error ?? "ok"), re-poll \(pending.body?["status"] as? String ?? pending.error ?? "?"), reopen \(reopened.error ?? "ok"), grant \(leaked)",
                    pass: poll.error == "InvalidStateError" && pending.body?["status"] as? String == "pending" && reopened.error == nil && !leaked))

    // Port open (idle), session and remembered grants.
    for remember in [false, true] {
        try await settle(link)
        let port = try await grant(link, origin: origin, device: device, remember: remember)
        let stream = hex()
        let o = await open(link, origin: origin, port: port, stream: stream)
        _ = try await killAgent()
        let read = await link.send("stream.read", origin: origin, ["stream": stream, "offset": 0, "maxBytes": 64, "waitMs": 0])
        let close = await link.send("port.close", origin: origin, ["port": port])
        let ports = (await link.send("serial.getPorts", origin: origin, [:])).body?["ports"] as? [[String: Any]] ?? []
        let reopen = await open(link, origin: origin, port: port, stream: hex())
        _ = await link.send("port.close", origin: origin, ["port": port])
        let expectedReopen = remember ? nil : "NotFoundError"
        rows.append(Row(stage: "port open, idle (\(remember ? "remembered" : "session") grant)",
                        expected: "read NetworkError; close ok; " + (remember ? "getPorts keeps it, reopen ok" : "grant gone, reopen NotFoundError"),
                        observed: "open \(o.error ?? "ok"), read \(read.error ?? "ok"), close \(close.error ?? "ok"), getPorts \(ports.count), reopen \(reopen.error ?? "ok")",
                        pass: o.error == nil && read.error == "NetworkError" && close.error == nil && reopen.error == expectedReopen && ports.count == (remember ? 1 : 0)))
        if remember { _ = await link.send("port.forget", origin: origin, ["port": port]) }
    }

    // Mid-transfer.
    try await settle(link)
    let port = try await grant(link, origin: origin, device: device, remember: true)
    let stream = hex()
    _ = await open(link, origin: origin, port: port, stream: stream)
    let transfer = Task { () -> (String, Int, ContinuousClock.Instant) in
        var tx = 0
        var rx = 0
        var n = 0
        while true {
            if let failed = await exchange(link, origin: origin, stream: stream, text: "1+1\r\n", expect: "2\r\n>>> ", tx: &tx, rx: &rx, timeout: .seconds(30)) {
                return (failed.error ?? "?", n, ContinuousClock.now)
            }
            n += 1
        }
    }
    try await Task.sleep(for: .seconds(2))
    t0 = clock.now
    _ = try await killAgent()
    let (error, exchanges, endedAt) = await transfer.value
    let after = endedAt - t0
    try await Task.sleep(for: .milliseconds(300))
    let held = holders("/dev/cu.usbserial-0001").filter { $0 == "WebSerial" }
    _ = await link.send("port.close", origin: origin, ["port": port])
    let again = hex()
    let reopen = await open(link, origin: origin, port: port, stream: again)
    var tx = 0
    var rx = 0
    let repl = await exchange(link, origin: origin, stream: again, text: "\r\n", expect: ">>> ", tx: &tx, rx: &rx)
    _ = await link.send("port.close", origin: origin, ["port": port])
    _ = await link.send("port.forget", origin: origin, ["port": port])
    rows.append(Row(stage: "mid-transfer (REPL exchanges)", expected: "in-flight call ends NetworkError within a hold; device released; close+reopen works",
                    observed: "\(exchanges) exchanges, then \(error) after \(ms(after)) ms; agent holds device: \(!held.isEmpty); reopen \(reopen.error ?? "ok"), REPL \(repl?.error ?? "ok")",
                    pass: error == "NetworkError" && after < .seconds(25) && reopen.error == nil && repl == nil))

    // Mid-chooser-grant: killed after select, before the page's re-poll collects the answer.
    for remember in [false, true] {
        try await settle(link)
        let request = hex()
        _ = await link.send("serial.requestPort", origin: origin, ["request": request, "filters": [], "waitMs": 0])
        let v = await link.send("ui.chooser.open", origin: nil, ["origin": origin])
        let devices = v.body?["devices"] as? [[String: Any]] ?? []
        let entry = devices.first { ($0["detail"] as? String ?? "").contains(device) || ($0["name"] as? String ?? "").contains(device) }?["device"] as? String ?? ""
        try await Task.sleep(for: .milliseconds(600))
        let s = await link.send("ui.chooser.select", origin: nil, ["session": v.body?["session"] as? String ?? "", "device": entry, "remember": remember])
        _ = try await killAgent()
        let repoll = await link.send("serial.requestPort", origin: origin, ["request": request, "filters": [], "waitMs": 0])
        let ports = (await link.send("serial.getPorts", origin: origin, [:])).body?["ports"] as? [[String: Any]] ?? []
        let reopened = await link.send("ui.chooser.open", origin: nil, ["origin": origin])
        if let session = reopened.body?["session"] as? String { _ = await link.send("ui.chooser.cancel", origin: nil, ["session": session]) }
        for p in ports { _ = await link.send("port.forget", origin: origin, ["port": p["port"] as? String ?? ""]) }
        rows.append(Row(stage: "mid-chooser-grant (\(remember ? "remembered" : "session"))",
                        expected: "re-poll pending (the answer died with the agent); " + (remember ? "grant survives on disk (getPorts 1)" : "no grant (getPorts 0)") + "; chooser can reopen",
                        observed: "select \(s.error ?? "ok"), re-poll \(repoll.body?["status"] as? String ?? repoll.error ?? "?"), getPorts \(ports.count), reopen \(reopened.error ?? "ok")",
                        pass: s.error == nil && repoll.body?["status"] as? String == "pending" && ports.count == (remember ? 1 : 0) && reopened.error == nil))
    }

    print("| Stage | Expected | Observed | Result |")
    print("| --- | --- | --- | --- |")
    for row in rows { print("| \(row.stage) | \(row.expected) | \(row.observed) | \(row.pass ? "pass" : "FAIL") |") }
    return rows.allSatisfy(\.pass) ? 0 : 1
}

// MARK: XPC message-shape fuzzing

@objc(WSFuzzString) protocol FuzzString { func handle(_ request: NSString, reply: @escaping @Sendable (Data) -> Void) }
@objc(WSFuzzDictionary) protocol FuzzDictionary { func handle(_ request: NSDictionary, reply: @escaping @Sendable (Data) -> Void) }
@objc(WSFuzzArray) protocol FuzzArray { func handle(_ request: NSArray, reply: @escaping @Sendable (Data) -> Void) }
@objc(WSFuzzNumber) protocol FuzzNumber { func handle(_ request: NSNumber, reply: @escaping @Sendable (Data) -> Void) }
@objc(WSFuzzOptional) protocol FuzzOptional { func handle(_ request: Data?, reply: @escaping @Sendable (Data) -> Void) }
@objc(WSFuzzReplyType) protocol FuzzReplyType { func handle(_ request: Data, reply: @escaping @Sendable (NSString) -> Void) }
@objc(WSFuzzNoReply) protocol FuzzNoReply { func handle(_ request: Data) }
@objc(WSFuzzUnknown) protocol FuzzUnknown { func ping(_ value: Data, reply: @escaping @Sendable (Data) -> Void) }

/// Sends one call through an interface of the wrong shape; true if anything came back within 2 s.
func shaped(_ service: String, _ proto: Protocol, _ invoke: @escaping @Sendable (Any, @escaping @Sendable () -> Void) -> Void) async -> String {
    let c = NSXPCConnection(machServiceName: service, options: [])
    c.remoteObjectInterface = NSXPCInterface(with: proto)
    c.resume()
    defer { c.invalidate() }
    return await withCheckedContinuation { (k: CheckedContinuation<String, Never>) in
        let once = Once(k)
        let proxy = c.remoteObjectProxyWithErrorHandler { error in once.resume("error \((error as NSError).code)") }
        invoke(proxy) { once.resume("replied") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { once.resume("no reply") }
    }
}

func rawXPC(_ service: String, _ messages: [xpc_object_t]) async -> String {
    let c = xpc_connection_create_mach_service(service, nil, 0)
    let events = Box()
    xpc_connection_set_event_handler(c) { event in
        events.append(xpc_get_type(event) == XPC_TYPE_ERROR ? "error" : "message")
    }
    xpc_connection_resume(c)
    for m in messages { xpc_connection_send_message(c, m) }
    try? await Task.sleep(for: .milliseconds(300))
    xpc_connection_cancel(c)
    return events.summary
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.withLock { items.append(s) } }
    var summary: String { lock.withLock { items.isEmpty ? "no events" : Dictionary(grouping: items, by: { $0 }).map { "\($0.key)×\($0.value.count)" }.sorted().joined(separator: " ") } }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func randomXPC(_ rng: inout SplitMix, depth: Int = 0) -> xpc_object_t {
    // Only dictionaries may be sent (anything else is a client-side API-misuse trap).
    switch depth == 0 ? 8 : depth > 2 ? Int.random(in: 0..<6, using: &rng) : Int.random(in: 0..<9, using: &rng) {
    case 0: return xpc_int64_create(Int64(bitPattern: rng.next()))
    case 1: return xpc_uint64_create(rng.next())
    case 2: return xpc_bool_create(rng.next() & 1 == 0)
    case 3:
        let bytes = (0..<Int.random(in: 0...512, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
        return bytes.withUnsafeBytes { xpc_data_create($0.baseAddress, $0.count) }
    case 4: return xpc_string_create(["handle:reply:", "root", "", String(repeating: "x", count: 5000), "bplist16"].randomElement(using: &rng)!)
    case 5: return xpc_double_create(Double(bitPattern: rng.next()))
    case 6:
        let a = xpc_array_create(nil, 0)
        for _ in 0..<Int.random(in: 0...4, using: &rng) { xpc_array_append_value(a, randomXPC(&rng, depth: depth + 1)) }
        return a
    default:
        let d = xpc_dictionary_create(nil, nil, 0)
        // Keys NSXPC itself uses, and others.
        for _ in 0..<Int.random(in: 0...6, using: &rng) {
            let key = ["root", "proxynum", "replysig", "sequence", "f", "msgid", "x", "selector"].randomElement(using: &rng)!
            xpc_dictionary_set_value(d, key, randomXPC(&rng, depth: depth + 1))
        }
        return d
    }
}

func fuzzXPC(_ link: Link, seed: UInt64, iterations: Int) async -> Int32 {
    guard let pid = agentPID() ?? { _ = link; return nil }() else {
        print("agent not running; send hello first")
        return 1
    }
    var failures = 0
    func healthy(_ label: String) async {
        link.reset()
        let r = await link.send("hello", origin: nil, ["maxChunkBytes": 1024])
        let now = agentPID()
        if r.error != nil || now != pid {
            failures += 1
            print("FAIL after \(label): hello \(r), agent pid \(String(describing: now)) (was \(pid))")
        }
    }
    let service = link.service
    let shapes: [(String, Protocol, @Sendable (Any, @escaping @Sendable () -> Void) -> Void)] = [
        ("NSString argument", FuzzString.self, { proxy, done in (proxy as? FuzzString)?.handle("{}" as NSString) { _ in done() } }),
        ("NSDictionary argument", FuzzDictionary.self, { proxy, done in (proxy as? FuzzDictionary)?.handle(["v": protocolVersion] as NSDictionary) { _ in done() } }),
        ("NSArray argument", FuzzArray.self, { proxy, done in (proxy as? FuzzArray)?.handle([1, "x"] as NSArray) { _ in done() } }),
        ("NSNumber argument", FuzzNumber.self, { proxy, done in (proxy as? FuzzNumber)?.handle(42) { _ in done() } }),
        ("nil Data", FuzzOptional.self, { proxy, done in (proxy as? FuzzOptional)?.handle(nil) { _ in done() } }),
        ("reply block expecting NSString", FuzzReplyType.self, { proxy, done in (proxy as? FuzzReplyType)?.handle(Data("{}".utf8)) { _ in done() } }),
        ("no reply block", FuzzNoReply.self, { proxy, done in (proxy as? FuzzNoReply)?.handle(Data("{}".utf8)); done() }),
        ("unknown selector", FuzzUnknown.self, { proxy, done in (proxy as? FuzzUnknown)?.ping(Data()) { _ in done() } }),
        ("64 MiB Data", FuzzOptional.self, { proxy, done in (proxy as? FuzzOptional)?.handle(Data(count: 64 << 20)) { _ in done() } }),
        ("256 MiB Data", FuzzOptional.self, { proxy, done in (proxy as? FuzzOptional)?.handle(Data(count: 256 << 20)) { _ in done() } }),
    ]
    for (label, proto, invoke) in shapes {
        let outcome = await shaped(service, proto, invoke)
        print("shape: \(label): \(outcome)")
        await healthy(label)
    }

    // Many connections at once, each with a request in flight.
    await withTaskGroup(of: Void.self) { group in
        for i in 0..<200 {
            group.addTask {
                let l = Link(service: service)
                _ = await l.send("echo", origin: "https://flood\(i % 7).example", ["data": ""])
                l.reset()
            }
        }
    }
    print("200 concurrent connections: done")
    await healthy("connection flood")

    var rng = SplitMix(state: seed)
    for batch in 0..<max(1, iterations / 50) {
        let messages = (0..<50).map { _ in randomXPC(&rng) }
        let outcome = await rawXPC(service, messages)
        if batch % 10 == 0 { print("raw xpc batch \(batch): \(outcome)") }
        await healthy("raw xpc batch \(batch) (seed \(seed))")
        if failures > 0 { break }
    }

    // Malformed JSON over the real interface.
    for i in 0..<iterations {
        var bytes = Data(#"{"v":\#(protocolVersion),"id":1,"type":"echo","origin":"https://a.example","body":{"data":""}}"#.utf8)
        for _ in 0..<Int.random(in: 1...6, using: &rng) { bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
        let c = NSXPCConnection(machServiceName: service, options: [])
        c.remoteObjectInterface = NSXPCInterface(with: BridgeXPC.self)
        c.resume()
        let reply: Data? = await withCheckedContinuation { (k: CheckedContinuation<Data?, Never>) in
            let once = Once(k)
            let proxy = c.remoteObjectProxyWithErrorHandler { _ in once.resume(nil) }
            (proxy as? BridgeXPC)?.handle(bytes) { once.resume($0) }
        }
        c.invalidate()
        guard let reply, let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              object["type"] as? String == "result" || (object["error"] as? [String: Any])?["name"] is String
        else {
            failures += 1
            print("FAIL json \(i) (seed \(seed)): \(reply.map { String(decoding: $0, as: UTF8.self) } ?? "no reply")")
            break
        }
    }
    await healthy("json mutations")
    print(failures == 0 ? "xpc fuzz: agent \(pid) survived everything, no respawn" : "xpc fuzz: \(failures) failure(s)")
    return failures == 0 ? 0 : 1
}

// MARK: Churn (ADR 0014)

/// Instances of `className` in the agent's heap, from heap(1).
func heapCount(_ pid: Int32, _ className: String) -> Int? {
    let line = run("/usr/bin/heap", [String(pid)]).split(separator: "\n").first { $0.split(separator: " ").contains(Substring(className)) }
    return line?.split(separator: " ").first.flatMap { Int($0) }
}

/// The agent's physical footprint in bytes, from footprint(1).
func footprintBytes(_ pid: Int32) -> String {
    run("/usr/bin/footprint", [String(pid)]).split(separator: "\n").first { $0.contains("Footprint:") }.map(String.init) ?? "?"
}

/// `calls` requests mixing accepted and rejected ones (secure-context refusal, malformed request, unknown
/// stream) with loopback streams opened and closed, over fresh connections every `perConnection` calls.
/// Prints the agent's XPC rich-error census before and after.
func churn(_ link: Link, calls: Int, perConnection: Int) async -> Int32 {
    _ = await link.send("hello", origin: nil, ["maxChunkBytes": 1024])
    guard let pid = agentPID() else {
        print("agent not running")
        return 1
    }
    let before = heapCount(pid, "OS_xpc_rich_error") ?? 0
    print("agent \(pid): OS_xpc_rich_error \(before) before; \(footprintBytes(pid))")
    let origin = "https://churn.example"
    var made = 0
    var onConnection = 0
    var failures = 0
    func expect(_ r: Reply, _ error: String?) {
        made += 1
        onConnection += 1
        if r.error != error { failures += 1 }
    }
    while made < calls {
        if onConnection >= perConnection {
            link.reset()
            onConnection = 0
        }
        let stream = hex()
        expect(await link.send("hello", origin: nil, ["maxChunkBytes": 1024]), nil)
        expect(await link.send("serial.getPorts", origin: origin, [:]), nil)
        expect(await link.send("serial.getPorts", origin: "http://churn.example", [:]), "SecurityError")
        expect(await link.send("serial.nope", origin: origin, [:]), "DataError")
        expect(await link.send("loopback.open", origin: origin, ["stream": stream]), nil)
        expect(await link.send("stream.write", origin: origin, ["stream": stream, "offset": 0, "data": "AAEC", "waitMs": 0]), nil)
        expect(await link.send("stream.close", origin: origin, ["stream": stream]), nil)
    }
    link.reset()
    try? await Task.sleep(for: .seconds(1))
    guard agentPID() == pid else {
        print("FAIL: agent pid changed during the run")
        return 1
    }
    let after = heapCount(pid, "OS_xpc_rich_error") ?? 0
    print("agent \(pid): \(made) calls, \(failures) unexpected replies; OS_xpc_rich_error \(after) after (+\(after - before)); \(footprintBytes(pid))")
    return failures == 0 ? 0 : 1
}

// MARK: Main

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write(Data("usage: bridge-client <service> <command> ...\n".utf8))
    exit(64)
}
let link = Link(service: args[1])
let a = Array(args.dropFirst(3))
var status: Int32 = 0
do {
    switch args[2] {
    case "hello":
        print(await link.send("hello", origin: nil, ["maxChunkBytes": 1 << 20]))
    case "grant":
        print(try await grant(link, origin: a[0], device: a[1], remember: a.count > 2 && a[2] == "remember"))
    case "raw":
        let body = (try? JSONSerialization.jsonObject(with: Data(a[2].utf8))) as? [String: Any] ?? [:]
        print(await link.send(a[0], origin: a[1] == "-" ? nil : a[1], body))
    case "inflight":
        // How many more held requests the site accepts (its in-flight quota is 128): occupies them for ~2 s.
        let first = await link.send("serial.watch", origin: a[0], ["known": [], "waitMs": 0])
        let ports = (first.body?["ports"] as? [[String: Any]] ?? []).map { $0.filter { $0.key != "info" } }
        let knownJSON = try JSONSerialization.data(withJSONObject: ports)
        let service = link.service
        let origin = a[0]
        let replies = await withTaskGroup(of: String.self) { group in
            for _ in 0..<140 {
                group.addTask {
                    let known = (try? JSONSerialization.jsonObject(with: knownJSON)) as? [[String: Any]] ?? []
                    return await Link(service: service).send("serial.watch", origin: origin, ["known": known, "waitMs": 2000]).error.map { "\($0)" } ?? "held"
                }
            }
            var all: [String] = []
            for await r in group { all.append(r) }
            return all
        }
        print("accepted \(replies.filter { $0 == "held" }.count) of 140; refused \(replies.filter { $0 != "held" }.count) \(Set(replies.filter { $0 != "held" }))")
    case "revoke-origin":
        let grants = (await link.send("ui.state", origin: nil, [:])).body?["grants"] as? [[String: Any]] ?? []
        for g in grants where g["origin"] as? String == a[0] { _ = await link.send("ui.revoke", origin: nil, ["port": g["port"] as? String ?? ""]) }
    case "hold":
        status = await hold(link, origin: a[0], port: a[1], seconds: Double(a[2]) ?? 5)
    case "try-open":
        let r = await open(link, origin: a[0], port: a[1], stream: hex())
        print(r.error ?? "opened")
        if r.error == nil { _ = await link.send("port.close", origin: a[0], ["port": a[1]]) }
    case "touch":
        status = await touch(link, origin: a[0], port: a[1], rounds: a.count > 2 ? Int(a[2]) ?? 5 : 5)
    case "matrix":
        status = try await matrix(link, origin: a[0], device: a[1])
    case "fuzz-xpc":
        status = await fuzzXPC(link, seed: UInt64(a[0]) ?? 1, iterations: Int(a[1]) ?? 500)
    case "churn":
        status = await churn(link, calls: Int(a[0]) ?? 10_000, perConnection: a.count > 1 ? Int(a[1]) ?? Int.max : Int.max)
    default:
        FileHandle.standardError.write(Data("unknown command \(args[2])\n".utf8))
        status = 64
    }
} catch {
    print("error: \(error)")
    status = 1
}
exit(status)
