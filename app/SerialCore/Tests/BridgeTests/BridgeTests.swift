import Foundation
import Testing
@testable import Bridge

let origin = "https://example.com"
let streamA = String(repeating: "a", count: 32)

func json(_ object: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

func request(_ type: String, id: Int = 1, origin: String? = origin, _ body: [String: Any]) -> Data {
    var object: [String: Any] = ["v": BridgeProtocol.version, "id": id, "type": type, "body": body]
    if let origin { object["origin"] = origin }
    return json(object)
}

struct Decoded {
    let id: Int
    let body: [String: Any]?
    let errorName: String?
    var errorMessage: String? = nil
}

func call(_ service: BridgeService, _ data: Data, client: ClientID = .local) async -> Decoded {
    let raw: Data = await service.handle(data, client: client)
    let reply = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
    #expect(reply["v"] as? Int == BridgeProtocol.version)
    let error = reply["error"] as? [String: Any]
    return Decoded(
        id: reply["id"] as! Int, body: reply["body"] as? [String: Any], errorName: error?["name"] as? String,
        errorMessage: error?["message"] as? String)
}

func b64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }

func bytes(_ body: [String: Any]?) -> [UInt8] {
    [UInt8](Data(base64Encoded: body?["data"] as? String ?? "")!)
}

@Suite struct Validation {
    let write: [String: Any] = ["stream": streamA, "offset": 0, "data": "AAEC", "waitMs": 0]

    @Test func acceptsWellFormedWrite() {
        let parsed = try? Envelope.parse(request("stream.write", write)).get()
        #expect(parsed == Envelope(id: 1, request: .streamWrite(
            origin: origin, stream: StreamID(raw: streamA), offset: 0, data: Data([0, 1, 2]), waitMs: 0, read: nil)))
    }

    @Test func acceptsWriteWithRead() {
        var body = write
        body["read"] = ["offset": 5, "maxBytes": 64, "errorsSeen": 1]
        let parsed = try? Envelope.parse(request("stream.write", body)).get()
        #expect(parsed == Envelope(id: 1, request: .streamWrite(
            origin: origin, stream: StreamID(raw: streamA), offset: 0, data: Data([0, 1, 2]), waitMs: 0,
            read: ReadRequest(offset: 5, maxBytes: 64, errorsSeen: 1))))
    }

    @Test func rejectsMalformedRead() {
        for read: [String: Any] in [["offset": 0], ["offset": 0, "maxBytes": 0], ["offset": 0, "maxBytes": 1, "x": 1]] {
            var body = write
            body["read"] = read
            #expect((try? Envelope.parse(request("stream.write", body)).get()) == nil)
        }
    }

    @Test(arguments: [
        ("unknown body field", #"{"extra": 1}"#),
        ("boolean offset", #"{"offset": true}"#),
        ("fractional offset", #"{"offset": 1.5}"#),
        ("negative offset", #"{"offset": -1}"#),
        ("unpadded base64", #"{"data": "AAE"}"#),
        ("base64 with whitespace", #"{"data": "AA EC"}"#),
        ("uppercase stream id", #"{"stream": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}"#),
        ("hold too long", #"{"waitMs": 999999}"#),
    ])
    func rejectsMalformedBody(name: String, changeJSON: String) {
        let change = try! JSONSerialization.jsonObject(with: Data(changeJSON.utf8)) as! [String: Any]
        let body = write.merging(change) { _, new in new }
        guard case let .failure(failure) = Envelope.parse(request("stream.write", body)) else {
            Issue.record("accepted \(name)")
            return
        }
        #expect(failure.id == 1)
    }

    @Test func rejectsEnvelopeProblems() {
        let cases: [Data] = [
            request("stream.write", origin: nil, write),
            request("stream.write", origin: "null", write),
            request("stream.write", origin: "https://example.com/path", write),
            request("stream.seek", write),
            request("hello", ["maxChunkBytes": 10]),
            json(["v": BridgeProtocol.version - 1, "id": 1, "type": "hello", "body": ["maxChunkBytes": 10]]),
            json(["v": BridgeProtocol.version, "id": 1, "type": "hello", "body": ["maxChunkBytes": 10], "x": 0]),
            json(["v": BridgeProtocol.version, "id": 0, "type": "hello", "body": ["maxChunkBytes": 10]]),
            Data("[1,2]".utf8),
            Data("not json".utf8),
        ]
        for data in cases {
            if case .success = Envelope.parse(data) { Issue.record("accepted \(String(decoding: data, as: UTF8.self))") }
        }
    }

    @Test func malformedRequestGetsDataErrorReply() async {
        let service = BridgeService()
        let reply = await call(service, request("echo", id: 9, ["data": "!!!!"]))
        #expect(reply.id == 9)
        #expect(reply.errorName == "DataError")
    }
}

@Suite struct Service {
    func limits(wait: Int = 200, capacity: Int = 8) -> BridgeService.Limits {
        var l = BridgeService.Limits()
        l.maxWaitMs = wait
        l.loopbackCapacity = capacity
        l.maxChunkBytes = 6
        l.maxLoopbackStreamsPerSite = 2
        return l
    }

    @Test func helloNegotiatesTheSmallerCeiling() async {
        let service = BridgeService(limits: limits())
        let hello = json(["v": BridgeProtocol.version, "id": 1, "type": "hello", "body": ["maxChunkBytes": 100]])
        #expect(await call(service, hello).body?["maxChunkBytes"] as? Int == 6)
        let small = json(["v": BridgeProtocol.version, "id": 1, "type": "hello", "body": ["maxChunkBytes": 4]])
        #expect(await call(service, small).body?["maxChunkBytes"] as? Int == 4)
    }

    @Test func echoReturnsTheSameBytes() async {
        let reply = await call(BridgeService(), request("echo", ["data": b64([1, 2, 3, 255])]))
        #expect(bytes(reply.body) == [1, 2, 3, 255])
    }

    @Test func resentWritesAndReadsAreIdempotent() async {
        let service = BridgeService(limits: limits())
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        let w = request("stream.write", ["stream": streamA, "offset": 0, "data": b64([1, 2, 3]), "waitMs": 0])
        #expect(await call(service, w).body?["offset"] as? Int == 3)
        #expect(await call(service, w).body?["offset"] as? Int == 3)
        // A resend that overlaps and extends the original only appends the new tail.
        let w2 = request("stream.write", ["stream": streamA, "offset": 1, "data": b64([2, 3, 4]), "waitMs": 0])
        let ack = await call(service, w2).body
        #expect(ack?["offset"] as? Int == 4)
        #expect(ack?["credit"] as? Int == 4)
        let r = request("stream.read", ["stream": streamA, "offset": 0, "maxBytes": 100, "waitMs": 0])
        #expect(bytes(await call(service, r).body) == [1, 2, 3, 4])
        #expect(bytes(await call(service, r).body) == [1, 2, 3, 4])
        let next = request("stream.read", ["stream": streamA, "offset": 4, "maxBytes": 100, "waitMs": 0])
        #expect(bytes(await call(service, next).body) == [])
        let gap = request("stream.write", ["stream": streamA, "offset": 9, "data": b64([9]), "waitMs": 0])
        #expect(await call(service, gap).errorName == "InvalidStateError")
    }

    @Test func readsAreCappedByMaxBytesAndChunkCeiling() async {
        let service = BridgeService(limits: limits())
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        let w = request("stream.write", ["stream": streamA, "offset": 0, "data": b64([0, 1, 2, 3, 4, 5]), "waitMs": 0])
        _ = await call(service, w)
        let r = request("stream.read", ["stream": streamA, "offset": 0, "maxBytes": 2, "waitMs": 0])
        #expect(bytes(await call(service, r).body) == [0, 1])
        let tooBig = request("stream.write", ["stream": streamA, "offset": 6, "data": b64(Array(repeating: 0, count: 7)), "waitMs": 0])
        #expect(await call(service, tooBig).errorName == "DataError")
    }

    @Test func heldReadReturnsWhenDataArrives() async {
        let service = BridgeService(limits: limits(wait: 5000))
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        let clock = ContinuousClock()
        let start = clock.now
        async let held = call(service, request("stream.read", id: 2, ["stream": streamA, "offset": 0, "maxBytes": 8, "waitMs": 5000]))
        try? await Task.sleep(for: .milliseconds(50))
        _ = await call(service, request("stream.write", ["stream": streamA, "offset": 0, "data": b64([7]), "waitMs": 0]))
        #expect(bytes(await held.body) == [7])
        #expect(clock.now - start < .seconds(2))
    }

    @Test func heldReadTimesOutEmptyAfterTheAppsMaxWait() async {
        let service = BridgeService(limits: limits(wait: 100))
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        let clock = ContinuousClock()
        let start = clock.now
        let reply = await call(service, request("stream.read", ["stream": streamA, "offset": 0, "maxBytes": 8, "waitMs": 60_000]))
        #expect(reply.errorName == nil)
        #expect(bytes(reply.body) == [])
        #expect(clock.now - start >= .milliseconds(100))
        #expect(clock.now - start < .seconds(5))
    }

    @Test func writeWithoutCreditWaitsForTheReader() async {
        let service = BridgeService(limits: limits(wait: 5000, capacity: 4))
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        let full = await call(service, request("stream.write", ["stream": streamA, "offset": 0, "data": b64([1, 2, 3, 4, 5]), "waitMs": 0]))
        #expect(full.body?["offset"] as? Int == 4)
        #expect(full.body?["credit"] as? Int == 0)
        async let blocked = call(service, request("stream.write", id: 3, ["stream": streamA, "offset": 4, "data": b64([5]), "waitMs": 5000]))
        try? await Task.sleep(for: .milliseconds(50))
        _ = await call(service, request("stream.read", ["stream": streamA, "offset": 2, "maxBytes": 1, "waitMs": 0]))
        let resumed = await blocked
        #expect(resumed.body?["offset"] as? Int == 5)
        #expect(resumed.body?["credit"] as? Int == 1)
    }

    @Test func streamsAreScopedToTheirOrigin() async {
        let service = BridgeService(limits: limits())
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        _ = await call(service, request("stream.write", ["stream": streamA, "offset": 0, "data": b64([1]), "waitMs": 0]))
        let other = request("stream.read", origin: "https://evil.example", ["stream": streamA, "offset": 0, "maxBytes": 8, "waitMs": 0])
        // Indistinguishable from a stream that is gone.
        #expect(await call(service, other).errorName == "NetworkError")
    }

    @Test func closeWakesAHeldRead() async {
        let service = BridgeService(limits: limits(wait: 5000))
        _ = await call(service, request("loopback.open", ["stream": streamA]))
        async let held = call(service, request("stream.read", id: 2, ["stream": streamA, "offset": 0, "maxBytes": 8, "waitMs": 5000]))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await call(service, request("stream.close", ["stream": streamA])).errorName == nil)
        #expect(await held.errorName == "InvalidStateError")
        #expect(await call(service, request("stream.close", ["stream": streamA])).errorName == nil)
    }

    @Test func limitsLoopbackStreamsPerSite() async {
        let service = BridgeService(limits: limits())
        for c in ["a", "b"] {
            #expect(await call(service, request("loopback.open", ["stream": String(repeating: c, count: 32)])).errorName == nil)
        }
        #expect(await call(service, request("loopback.open", ["stream": streamA])).errorName == nil)
        #expect(await call(service, request("loopback.open", ["stream": String(repeating: "c", count: 32)])).errorName == "InvalidStateError")
    }
}

@Suite struct Hardening {
    /// Plain-HTTP origins are served like any other (ADR 0015); only malformed ones are refused.
    @Test func plainHTTPOriginsAreServedNatively() async {
        let service = BridgeService()
        for o in ["http://example.com", "http://192.168.1.10:8123", "https://example.com", "http://localhost:8080"] {
            #expect(await call(service, request("echo", origin: o, ["data": ""])).errorName == nil, "\(o)")
        }
        for o in ["null", "file://", "ftp://example.com", "http://example.com/path"] {
            #expect(await call(service, request("echo", origin: o, ["data": ""])).errorName == "DataError", "\(o)")
        }
    }

    @Test func maxSizeWorstCaseBase64FitsTheRequestCapAndReplyIsUnescaped() async {
        // 0xFF bytes encode to all-'/' base64, the worst case for JSON slash escaping.
        let payload = Data(repeating: 0xFF, count: BridgeProtocol.maxDataBytes)
        let object: [String: Any] = ["v": BridgeProtocol.version, "id": 5, "type": "echo", "origin": origin, "body": ["data": payload.base64EncodedString()]]
        let json = try! JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        let raw: Data = await BridgeService().handle(json)
        #expect(raw.count < payload.count / 3 * 4 + 1024)
        #expect(!raw.contains(Data(#"\/"#.utf8)))
        let reply = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
        #expect(reply["type"] as? String == "result")
    }

    @Test func errorMessagesAreBounded() async {
        let longKey = String(repeating: "k", count: 5000)
        let raw: Data = await BridgeService().handle(request("echo", ["data": "", longKey: 1]))
        let reply = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
        let message = (reply["error"] as? [String: Any])?["message"] as? String
        #expect((message?.count ?? .max) <= 500)
    }
}
