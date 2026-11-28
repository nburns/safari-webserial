import Foundation
import SerialCore
import TestSupport
import Testing
@testable import Bridge

// Seeded, structured fuzzing of the bridge's native surface (ADR 0013). The extension is untrusted input
// (AGENTS.md): whatever arrives, the app must answer every request with a well-formed, routable reply whose
// errors carry one of the protocol's names, within its hold limit, without crashing, and without one
// origin learning anything about another's grants, streams or devices.
//
// Reproduce a failure with the seed it reports:
//   WEBSERIAL_FUZZ_SEED=<seed> WEBSERIAL_FUZZ_ITERATIONS=<n> swift test --filter Fuzz

/// SplitMix64: tiny, fast, and the same sequence on every machine for a given seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum FuzzConfig {
    static let environment = ProcessInfo.processInfo.environment
    /// Fixed seeds by default so CI is reproducible; set WEBSERIAL_FUZZ_SEED to explore others.
    static let seeds: [UInt64] = environment["WEBSERIAL_FUZZ_SEED"].flatMap(UInt64.init).map { [$0] } ?? [1, 0x5EED, 20_261_125]
    static let iterations = environment["WEBSERIAL_FUZZ_ITERATIONS"].flatMap(Int.init) ?? 1500
}

private let victim = "https://victim.example"
private let adversary = "https://adversary.example"
private let canary = Data("VICTIM-CANARY-7f3a9c".utf8)

/// What a page can make the background send, plus the background's own hello.
private let pageTypes = [
    "hello", "echo", "loopback.open", "stream.write", "stream.read", "stream.close", "serial.requestPort",
    "serial.getPorts", "serial.watch", "port.forget", "port.open", "port.close", "port.setSignals", "port.getSignals",
    "port.flushInput", "port.flushOutput", "port.drain",
]
/// The popup's requests. They act for the user (revoking a grant is their purpose; ADR 0011), so they are fuzzed
/// for robustness only, not against the victim's integrity.
private let uiTypes = [
    "ui.state", "ui.revoke", "ui.chooser.open", "ui.chooser.poll", "ui.chooser.select", "ui.chooser.cancel",
]
private let types = pageTypes + uiTypes

/// What the fuzzer knows about the victim, so it can aim at it.
struct Targets {
    var victimStream: String
    var victimPort: String
    var devicePath: String
}

struct RequestFuzzer {
    var rng: SeededGenerator
    let targets: Targets
    var nextID = 1

    init(seed: UInt64, targets: Targets) {
        rng = SeededGenerator(seed: seed)
        self.targets = targets
    }

    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < p }
    mutating func pick<T>(_ options: [T]) -> T { options.randomElement(using: &rng)! }

    mutating func hexID() -> String {
        if chance(0.3) { return pick([targets.victimStream, targets.victimPort]) }
        return (0..<32).map { _ in String("0123456789abcdef".randomElement(using: &rng)!) }.joined()
    }

    mutating func offset() -> Int {
        pick([0, 0, 1, 3, 64, 65_536, 1 << 20, 9_007_199_254_740_991, Int.random(in: 0...4096, using: &rng)])
    }

    mutating func base64() -> String {
        Data((0..<Int.random(in: 0...64, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }).base64EncodedString()
    }

    /// A well-formed body for `type`, aimed at the victim's ids some of the time.
    mutating func body(_ type: String) -> [String: Any] {
        switch type {
        case "hello": return ["maxChunkBytes": pick([1, 1024, 16 << 20])]
        case "echo": return ["data": base64()]
        case "loopback.open", "stream.close": return ["stream": hexID()]
        case "stream.write":
            var b: [String: Any] = ["stream": hexID(), "offset": offset(), "data": base64(), "waitMs": pick([0, 5, 50])]
            if chance(0.3) { b["read"] = ["offset": offset(), "maxBytes": pick([1, 4096, 16 << 20]), "errorsSeen": pick([0, 1, 99])] }
            return b
        case "stream.read":
            return ["stream": hexID(), "offset": offset(), "maxBytes": pick([1, 4096, 16 << 20]), "waitMs": pick([0, 5, 50]), "errorsSeen": pick([0, 2])]
        case "serial.requestPort":
            return ["request": hexID(), "filters": chance(0.5) ? [] : [["usbVendorId": 0x10C4]], "waitMs": pick([0, 5])]
        case "serial.getPorts", "ui.state": return [:]
        case "serial.watch":
            return ["known": chance(0.5) ? [] : [["port": hexID(), "epoch": pick([0, 1, 7]), "connected": chance(0.5)]], "waitMs": pick([0, 5])]
        case "port.forget", "port.close", "port.getSignals", "port.flushInput", "ui.revoke": return ["port": hexID()]
        case "port.open":
            return ["port": hexID(), "stream": hexID(), "baudRate": pick([1, 1200, 115_200, 4_294_967_295]), "dataBits": 8,
                    "stopBits": 1, "parity": "none", "flowControl": "none"]
        case "port.setSignals": return ["port": hexID(), "dataTerminalReady": chance(0.5), "break": false]
        case "port.flushOutput": return ["port": hexID(), "offset": offset()]
        case "port.drain": return ["port": hexID(), "offset": offset(), "waitMs": pick([0, 5])]
        case "ui.chooser.open": return ["origin": pick([adversary, victim, "http://x.lan"])]
        case "ui.chooser.poll", "ui.chooser.cancel": return ["session": hexID()]
        case "ui.chooser.select": return ["session": hexID(), "device": hexID(), "remember": chance(0.5)]
        default: return [:]
        }
    }

    mutating func validRequest(from candidates: [String] = types) -> (type: String, object: [String: Any]) {
        let type = pick(candidates)
        var object: [String: Any] = ["v": BridgeProtocol.version, "id": nextID, "type": type, "body": body(type)]
        nextID += 1
        if !type.hasPrefix("ui."), type != "hello" { object["origin"] = adversary }
        return (type, object)
    }

    /// Values of the wrong type or out of range.
    mutating func hostileValue() -> Any {
        pick([
            NSNull(), true, false, 0, -1, 1.5, -0.0, Double.greatestFiniteMagnitude, Int.max, Int.min,
            9_007_199_254_740_992, UInt64.max, "", "x", String(repeating: "A", count: 70_000),
            String(repeating: "\u{301}", count: 5000), "\u{0}", "AAAA====", "A", "@@@@", [] as [Any], [1, 2],
            ["nested": ["deeper": [:] as [String: Any]]], hexID().uppercased(), String(hexID().dropLast()),
            hexID() + "0", "https://a.example/path", "HTTPS://A.EXAMPLE", "https://user@a.example",
            "javascript:alert(1)", "null", "http://[::1", "https://a.example:99999", "https://\u{1F600}.example",
        ] as [Any])
    }

    /// A request that the schema must reject: one structural change to a valid one.
    mutating func invalidRequest() -> [String: Any] {
        var object = validRequest().object
        var body = object["body"] as! [String: Any]
        switch Int.random(in: 0..<9, using: &rng) {
        case 0: body["unexpected\(Int.random(in: 0...9, using: &rng))"] = hostileValue()
        case 1 where !body.isEmpty: body.removeValue(forKey: pick(Array(body.keys)))
        case 2 where !body.isEmpty: body[pick(Array(body.keys))] = hostileValue()
        case 3:
            let v = BridgeProtocol.version
            object["v"] = pick([v - 1, v + 1, "\(v)", Double(v) + 0.5, NSNull()] as [Any])
        case 4: object["id"] = pick([0, -3, 1.5, "1", NSNull(), 9_007_199_254_740_992] as [Any])
        case 5:
            // Page requests need their origin; the extension's own must not carry one.
            if object["origin"] != nil { object.removeValue(forKey: "origin") } else { object["origin"] = adversary }
        case 6 where object["origin"] != nil: object["origin"] = hostileValue()
        case 7: object["type"] = pick(["", "Echo", "ui.", "port.open ", "__proto__", "x".padding(toLength: 40, withPad: "y", startingAt: 0)])
        default: object["extra"] = 1
        }
        object["body"] = body
        return object
    }

    /// Bytes that are not a request at all, or barely.
    mutating func rawBytes() -> Data {
        switch Int.random(in: 0..<8, using: &rng) {
        case 0: return Data((0..<Int.random(in: 0...256, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
        case 1:
            let valid = try! JSONSerialization.data(withJSONObject: validRequest().object)
            return valid.prefix(Int.random(in: 0..<valid.count, using: &rng))
        case 2:
            var valid = try! JSONSerialization.data(withJSONObject: validRequest().object)
            for _ in 0..<Int.random(in: 1...4, using: &rng) {
                valid[Int.random(in: 0..<valid.count, using: &rng)] = pick([0xFF, 0xC0, 0x80, 0xED, 0x00, 0x22, 0x5C])
            }
            return valid
        case 3:
            let depth = pick([100, 1000, 100_000])
            return Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
        case 4: return Data(#"{"v":\#(BridgeProtocol.version),"id":1,"type":"echo","origin":"https://a.example","body":{"data":"\#(String(repeating: "A", count: 4 * pick([1, 1000])))=","x":1e999}}"#.utf8)
        case 5: return Data(#"{"v":\#(BridgeProtocol.version),"id":1,"type":"hello","body":{"maxChunkBytes":1},"type":"ui.state"}"#.utf8)
        case 6: return Data(#"{"v":\#(BridgeProtocol.version),"id":1,"type":"echo","origin":"https://a.example","body":{"data":"𐀀"}}"#.utf8)
        default: return Data(#"{"v":\#(BridgeProtocol.version),"id":1,"type":"\#(pick(types))","body":{"\ud800":1}}"#.utf8)
        }
    }
}

/// What every reply must be, whatever the request was.
private func checkReply(_ raw: Data, requestID: Int?, context: String) -> [String: Any]? {
    guard let reply = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
        Issue.record("reply is not a JSON object: \(context)")
        return nil
    }
    #expect(reply["v"] as? Int == BridgeProtocol.version, "\(context)")
    let id = reply["id"] as? Int
    if let requestID { #expect(id == requestID, "reply not routed to its request: \(context)") } else { #expect(id != nil, "\(context)") }
    switch reply["type"] as? String {
    case "result":
        #expect(reply["body"] is [String: Any], "\(context)")
    case "error":
        #expect(raw.count < 2048, "oversized error reply (\(raw.count) bytes): \(context)")
        let error = reply["error"] as? [String: Any]
        let name = error?["name"] as? String
        #expect(name.flatMap(ErrorName.init(rawValue:)) != nil, "untyped error \(String(describing: name)): \(context)")
        let message = error?["message"] as? String ?? ""
        // The extension rejects error messages over 1000 UTF-16 units (wireError), which would turn a typed
        // error into a timeout.
        #expect(message.utf16.count <= 500, "error message of \(message.utf16.count) UTF-16 units: \(context)")
    default:
        Issue.record("reply type \(String(describing: reply["type"])): \(context)")
    }
    return reply
}

/// Bounded wait: a request may hold for the app's maxWaitMs, never longer.
private func handle(_ service: BridgeService, _ data: Data, within: Duration = .seconds(5)) async -> Data? {
    await withTaskGroup(of: Data?.self) { group in
        group.addTask { await service.handle(data, client: ClientID(pid: 7)) }
        group.addTask {
            try? await Task.sleep(for: within)
            return nil
        }
        let first = await group.next()!
        group.cancelAll()
        return first
    }
}

/// Everything decoded `data` fields carry, anywhere in a reply.
private func payloads(_ value: Any) -> [Data] {
    if let dict = value as? [String: Any] {
        return dict.flatMap { key, v in key == "data" ? [(v as? String).flatMap { Data(base64Encoded: $0) } ?? Data()] : payloads(v) }
    }
    if let array = value as? [Any] { return array.flatMap(payloads) }
    return []
}

@Suite(.serialized) struct Fuzz {
    struct Victim {
        let h: Harness
        let pty: PTYPair
        let targets: Targets
        let loopback: String
    }

    static func limits() -> BridgeService.Limits {
        var l = Harness.limits()
        l.maxWaitMs = 20
        l.chooserInputGuard = .zero
        return l
    }

    /// A victim origin holding a granted, open PTY port and a loopback stream with a canary in it.
    static func victimSetup() async throws -> Victim {
        let pty = try PTYPair()
        let device = usbDevice(pty.first, registryID: 1)
        let h = Harness(user: .picks(.persistent), devices: [device], limits: limits())
        // Pre-seed the grant rather than race the chooser select against the 20ms fuzz deadline (flaky on CI).
        let port = try h.grants.add(origin: victim, device: device, lifetime: .persistent).id.raw
        #expect(await h.open(port, stream: hexID("e"), origin: victim).errorName == nil)
        let loopback = hexID("d")
        #expect(await h.send("loopback.open", origin: victim, ["stream": loopback]).errorName == nil)
        _ = await h.send("stream.write", origin: victim, ["stream": loopback, "offset": 0, "data": canary.base64EncodedString(), "waitMs": 0])
        return Victim(h: h, pty: pty, targets: Targets(victimStream: hexID("e"), victimPort: port, devicePath: pty.first), loopback: loopback)
    }

    /// The victim is exactly as it was: its grant, its open port, its canary.
    static func checkVictim(_ v: Victim, seed: UInt64) async {
        #expect(v.h.grants.grants(origin: victim).map(\.id.raw) == [v.targets.victimPort], "seed \(seed)")
        #expect(v.h.grants.grants(origin: adversary).isEmpty, "adversary obtained a grant, seed \(seed)")
        #expect(await v.h.service.connectedPorts.map(\.raw) == [v.targets.victimPort], "seed \(seed)")
        let read = await v.h.send("stream.read", origin: victim, ["stream": v.loopback, "offset": 0, "maxBytes": 64, "waitMs": 0])
        #expect(bytes(read.body) == [UInt8](canary), "seed \(seed)")
    }

    static func checkNoLeak(_ reply: [String: Any], raw: Data, v: Victim, type: String?, seed: UInt64, i: Int) {
        // The popup's ui.* requests legitimately show device names and grants; pages never can.
        if let type, type.hasPrefix("ui.") { return }
        let text = String(decoding: raw, as: UTF8.self)
        for secret in [v.targets.victimPort, v.targets.devicePath, "CP2102", "Silicon Labs", victim] {
            #expect(!text.contains(secret), "reply leaks \(secret): seed \(seed) iteration \(i)")
        }
        for data in payloads(reply) where data.range(of: Data("CANARY".utf8)) != nil {
            Issue.record("reply leaks the victim's stream data: seed \(seed) iteration \(i)")
        }
    }

    @Test(arguments: FuzzConfig.seeds) func validRequestsAimedAtAnotherOrigin(seed: UInt64) async throws {
        guard PTYPair.isAvailable else { return }
        let v = try await Self.victimSetup()
        var fuzzer = RequestFuzzer(seed: seed, targets: v.targets)
        for i in 0..<FuzzConfig.iterations {
            let (type, object) = fuzzer.validRequest(from: pageTypes)
            let data = try JSONSerialization.data(withJSONObject: object)
            guard let raw = await handle(v.h.service, data) else {
                Issue.record("hang: seed \(seed) iteration \(i) \(type)")
                return
            }
            guard let reply = checkReply(raw, requestID: object["id"] as? Int, context: "seed \(seed) iteration \(i) \(type)") else { return }
            Self.checkNoLeak(reply, raw: raw, v: v, type: type, seed: seed, i: i)
        }
        await Self.checkVictim(v, seed: seed)
    }

    @Test(arguments: FuzzConfig.seeds) func popupRequestsNeverCrashOrHang(seed: UInt64) async throws {
        guard PTYPair.isAvailable else { return }
        let v = try await Self.victimSetup()
        var fuzzer = RequestFuzzer(seed: seed &+ 4, targets: v.targets)
        for i in 0..<FuzzConfig.iterations / 3 {
            let (type, object) = fuzzer.validRequest()
            let data = try JSONSerialization.data(withJSONObject: object)
            guard let raw = await handle(v.h.service, data) else {
                Issue.record("hang: seed \(seed) iteration \(i) \(type)")
                return
            }
            _ = checkReply(raw, requestID: object["id"] as? Int, context: "seed \(seed) iteration \(i) \(type)")
        }
        #expect(v.h.grants.grants(origin: adversary).isEmpty, "a forged chooser token granted access: seed \(seed)")
    }

    @Test(arguments: FuzzConfig.seeds) func malformedRequestsAreRejectedAsDataError(seed: UInt64) async throws {
        guard PTYPair.isAvailable else { return }
        let v = try await Self.victimSetup()
        var fuzzer = RequestFuzzer(seed: seed &+ 1, targets: v.targets)
        for i in 0..<FuzzConfig.iterations {
            let object = fuzzer.invalidRequest()
            let data = try JSONSerialization.data(withJSONObject: object)
            guard let raw = await handle(v.h.service, data) else {
                Issue.record("hang: seed \(seed) iteration \(i)")
                return
            }
            let id = object["id"] as? Int
            guard let reply = checkReply(raw, requestID: nil, context: "seed \(seed) iteration \(i)") else { return }
            if reply["type"] as? String == "result" {
                // Some changes keep a request valid (a different but legal value); that is fine only if the
                // schema really admits it, which a reparse proves.
                #expect((try? Envelope.parse(data).get()) != nil, "accepted a request the schema rejects: seed \(seed) iteration \(i)")
            } else if (try? Envelope.parse(data).get()) == nil {
                #expect((reply["error"] as? [String: Any])?["name"] as? String == "DataError", "seed \(seed) iteration \(i)")
                if let id, id >= 1, id <= 9_007_199_254_740_991, object["v"] as? Int == BridgeProtocol.version {
                    #expect(reply["id"] as? Int == id || reply["id"] as? Int == 0)
                }
            }
            Self.checkNoLeak(reply, raw: raw, v: v, type: object["type"] as? String, seed: seed, i: i)
        }
        await Self.checkVictim(v, seed: seed)
    }

    @Test(arguments: FuzzConfig.seeds) func garbageBytesNeverCrashOrHang(seed: UInt64) async throws {
        guard PTYPair.isAvailable else { return }
        let v = try await Self.victimSetup()
        var fuzzer = RequestFuzzer(seed: seed &+ 2, targets: v.targets)
        for i in 0..<FuzzConfig.iterations / 3 {
            let data = fuzzer.rawBytes()
            guard let raw = await handle(v.h.service, data) else {
                Issue.record("hang: seed \(seed) iteration \(i)")
                return
            }
            _ = checkReply(raw, requestID: nil, context: "seed \(seed) iteration \(i)")
        }
        await Self.checkVictim(v, seed: seed)
    }

    /// Stream offsets and credit from an adversary on its own stream: replays, reordering, jumps, overflow.
    @Test(arguments: FuzzConfig.seeds) func offsetsAndCreditCannotBeOverflowed(seed: UInt64) async throws {
        var l = Self.limits()
        l.loopbackCapacity = 4096
        let h = Harness(limits: l)
        var rng = SeededGenerator(seed: seed &+ 3)
        let stream = hexID("a")
        #expect(await h.send("loopback.open", origin: adversary, ["stream": stream]).errorName == nil)
        var model: [UInt8] = []
        var acked = 0
        for i in 0..<FuzzConfig.iterations {
            let roll = Int.random(in: 0..<10, using: &rng)
            if roll < 5 {
                let start = [0, acked, model.count, model.count + 1, Int.random(in: 0...(model.count + 8), using: &rng), 9_007_199_254_740_991]
                    .randomElement(using: &rng)!
                let length = [0, 1, 100, 4096, 5000].randomElement(using: &rng)!
                let chunk = (0..<length).map { UInt8(truncatingIfNeeded: start &+ $0) }
                let reply = await h.send("stream.write", origin: adversary, id: i + 1, ["stream": stream, "offset": start, "data": b64(chunk), "waitMs": 0])
                if start > model.count {
                    #expect(reply.errorName == "InvalidStateError", "seed \(seed) iteration \(i): write past the end")
                } else {
                    #expect(reply.errorName == nil, "seed \(seed) iteration \(i)")
                    let fresh = chunk.dropFirst(model.count - start)
                    let room = 4096 - (model.count - acked)
                    model += fresh.prefix(max(0, room))
                    #expect(reply.body?["offset"] as? Int == model.count, "seed \(seed) iteration \(i)")
                    #expect(reply.body?["credit"] as? Int == 4096 - (model.count - acked), "seed \(seed) iteration \(i)")
                }
            } else {
                let at = [acked, max(0, acked - 1), model.count, model.count + 1, 0, Int.random(in: 0...(model.count + 4), using: &rng)]
                    .randomElement(using: &rng)!
                let reply = await h.send("stream.read", origin: adversary, id: i + 1, ["stream": stream, "offset": at, "maxBytes": 512, "waitMs": 0])
                if at > model.count {
                    #expect(reply.errorName == "InvalidStateError", "seed \(seed) iteration \(i): read past the end")
                } else if at < acked {
                    #expect(bytes(reply.body).isEmpty, "seed \(seed) iteration \(i): stale read must be empty")
                } else {
                    acked = at
                    #expect(bytes(reply.body) == Array(model[at..<min(model.count, at + 512)]), "seed \(seed) iteration \(i)")
                }
            }
        }
    }

    @Test func pathologicalInputsSeenInDevelopment() async throws {
        let service = BridgeService(limits: Self.limits())
        let cases: [String] = [
            // A field name that is one grapheme cluster of 5000 combining marks: prefix(500) by Character would
            // keep all of it, and the extension would drop the 10 KB error as malformed.
            #"{"v":\#(BridgeProtocol.version),"id":3,"type":"echo","origin":"https://a.example","body":{"data":"","a\#(String(repeating: "\\u0301", count: 5000))":1}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":4,"type":"echo","origin":"https://a.example","body":{"\ud800":1,"data":""}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":5,"type":"echo","origin":"https://a.example","body":{"data":"AAAA","data":"BBBB"}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":6,"type":"stream.read","origin":"https://a.example","body":{"stream":"\#(hexID("a"))","offset":1e2,"maxBytes":1,"waitMs":0}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":7,"type":"stream.read","origin":"https://a.example","body":{"stream":"\#(hexID("a"))","offset":18446744073709551615,"maxBytes":1,"waitMs":0}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":8,"type":"stream.read","origin":"https://a.example","body":{"stream":"\#(hexID("a"))","offset":-9223372036854775808,"maxBytes":1,"waitMs":0}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":9,"type":"port.open","origin":"https://a.example","body":{"port":"\#(hexID("a"))","stream":"\#(hexID("b"))","baudRate":4294967296,"dataBits":8,"stopBits":1,"parity":"none","flowControl":"none"}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":10,"type":"echo","origin":"https://a.example","body":{"data":"AR=="}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":11,"type":"echo","origin":"https://a.example","body":{"data":"AQ==AQ=="}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":12,"type":"echo","origin":"https://a.example","body":{"data":"=AAA"}}"#,
            #"{"v":\#(BridgeProtocol.version),"id":13,"type":"serial.watch","origin":"https://a.example","body":{"known":[{"port":"\#(hexID("a"))","epoch":1,"connected":true},{"port":"\#(hexID("a"))","epoch":2,"connected":false}],"waitMs":0}}"#,
        ]
        for (n, text) in cases.enumerated() {
            let raw = try #require(await handle(service, Data(text.utf8)), "case \(n) hung")
            let reply = try #require(checkReply(raw, requestID: nil, context: "case \(n)"))
            // "AR==" has non-zero padding bits; accepting it is harmless, refusing it too.
            if n != 7 {
                #expect(reply["type"] as? String == "error", "case \(n) was accepted: \(String(decoding: raw, as: UTF8.self))")
            }
        }
    }
}

@Suite struct DuplicateKeyScan {
    /// A JSON value built as text, with duplicate keys possible, and whether it has any.
    indirect enum Value {
        case object([(String, Value)])
        case array([Value])
        case string(String)
        case number(Int)

        var text: String {
            switch self {
            case let .object(pairs): "{" + pairs.map { Self.quote($0.0) + ":" + $0.1.text }.joined(separator: ",") + "}"
            case let .array(items): "[" + items.map(\.text).joined(separator: ",") + "]"
            case let .string(s): Self.quote(s)
            case let .number(n): String(n)
            }
        }

        var hasDuplicate: Bool {
            switch self {
            case let .object(pairs): Set(pairs.map(\.0)).count != pairs.count || pairs.contains { $0.1.hasDuplicate }
            case let .array(items): items.contains(where: \.hasDuplicate)
            default: false
            }
        }

        /// Escapes some characters as \uXXXX at random-looking but deterministic places, so equal keys can
        /// differ in their raw bytes.
        static func quote(_ s: String) -> String {
            var out = "\""
            for (i, scalar) in s.unicodeScalars.enumerated() {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                default: out += (i + s.count) % 3 == 0 ? String(format: "\\u%04x", scalar.value) : String(scalar)
                }
            }
            return out + "\""
        }
    }

    static func random(_ rng: inout SeededGenerator, depth: Int) -> Value {
        let keys = ["a", "b", "\"", "\\", "data", "é", "a\"b"]
        switch depth > 3 ? 2 : Int.random(in: 0..<4, using: &rng) {
        case 0: return .object((0..<Int.random(in: 0...4, using: &rng)).map { _ in (keys.randomElement(using: &rng)!, random(&rng, depth: depth + 1)) })
        case 1: return .array((0..<Int.random(in: 0...3, using: &rng)).map { _ in random(&rng, depth: depth + 1) })
        case 2: return .string(keys.randomElement(using: &rng)! + "\\\"x")
        default: return .number(Int.random(in: -5...5, using: &rng))
        }
    }

    @Test func findsExactlyTheDuplicatesAReferenceModelFinds() throws {
        var rng = SeededGenerator(seed: FuzzConfig.seeds[0])
        var withDuplicates = 0
        for i in 0..<FuzzConfig.iterations {
            let value = Value.object([("root", Self.random(&rng, depth: 0))])
            let json = Data(value.text.utf8)
            _ = try JSONSerialization.jsonObject(with: json)
            let found = (try? DuplicateKeys.check(json)) == nil
            #expect(found == value.hasDuplicate, "iteration \(i): \(value.text)")
            if value.hasDuplicate { withDuplicates += 1 }
        }
        #expect(withDuplicates > FuzzConfig.iterations / 10, "the generator should exercise duplicates")
    }
}
