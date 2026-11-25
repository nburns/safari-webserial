import Foundation

/// Bridge protocol v1 (docs/protocol.md). Mirrors extension/src/protocol; keep the two in lockstep.
public enum BridgeProtocol {
    public static let version = 1
    /// Hard cap on any `data` field, matching MAX_DATA_BYTES in the extension (ADR 0007).
    public static let maxDataBytes = 16 * 1024 * 1024
    public static let maxWaitMs = 120_000
    /// Raw request size cap, checked before parsing: largest base64 payload plus envelope slack.
    public static let maxRequestBytes = (maxDataBytes + 2) / 3 * 4 + 64 * 1024
}

/// DOMException-compatible error names that may cross the bridge.
public enum ErrorName: String, Sendable, CaseIterable {
    case securityError = "SecurityError"
    case notFoundError = "NotFoundError"
    case invalidStateError = "InvalidStateError"
    case networkError = "NetworkError"
    case notSupportedError = "NotSupportedError"
    case notAllowedError = "NotAllowedError"
    case abortError = "AbortError"
    case bufferOverrunError = "BufferOverrunError"
    case breakError = "BreakError"
    case framingError = "FramingError"
    case parityError = "ParityError"
    case unknownError = "UnknownError"
    case dataError = "DataError"
    case timeoutError = "TimeoutError"
}

public struct BridgeError: Error, Equatable, Sendable {
    public let name: ErrorName
    public let message: String

    public init(_ name: ErrorName, _ message: String) {
        self.name = name
        self.message = message
    }
}

/// 128-bit stream id chosen by the extension, scoped to the requesting origin.
public struct StreamID: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    public var description: String { raw }
}

public enum Request: Equatable, Sendable {
    /// The page origin behind the request; nil for the background's own hello.
    public var origin: String? {
        switch self {
        case .hello: nil
        case let .echo(origin, _), let .loopbackOpen(origin, _), let .streamClose(origin, _): origin
        case let .streamWrite(origin, _, _, _, _), let .streamRead(origin, _, _, _, _): origin
        }
    }

    case hello(maxChunkBytes: Int)
    case echo(origin: String, data: Data)
    case loopbackOpen(origin: String, stream: StreamID)
    case streamWrite(origin: String, stream: StreamID, offset: Int, data: Data, waitMs: Int)
    case streamRead(origin: String, stream: StreamID, offset: Int, maxBytes: Int, waitMs: Int)
    case streamClose(origin: String, stream: StreamID)
}

public struct Envelope: Equatable, Sendable {
    public let id: Int
    public let request: Request
}

public enum Reply: Sendable {
    case result(id: Int, body: [String: any Sendable])
    case error(id: Int, BridgeError)
}

// Origins as serialized by URL.origin for http(s); same pattern as the extension.
nonisolated(unsafe) private let originPattern = #/https?://(?:[a-z0-9.\-]+|\[[0-9a-f:.]+\])(?::[0-9]{1,5})?/#
nonisolated(unsafe) private let streamPattern = #/[0-9a-f]{32}/#
private let maxID = 9_007_199_254_740_991 // Number.MAX_SAFE_INTEGER

extension Envelope {
    /// Parses and fully validates one request. On failure, `id` is the request id if it was readable.
    public static func parse(_ json: Data) -> Result<Envelope, ParseFailure> {
        guard json.count <= BridgeProtocol.maxRequestBytes else {
            return .failure(ParseFailure(id: nil, violation: ProtocolViolation(path: "request", detail: "too large")))
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: json)
        } catch {
            return .failure(ParseFailure(id: nil, violation: ProtocolViolation(path: "request", detail: "not JSON")))
        }
        var readableID: Int?
        do throws(ProtocolViolation) {
            var f = try Fields(object, path: "request")
            let id = try f.integer("id", min: 1, max: maxID)
            readableID = id
            try f.literal("v", BridgeProtocol.version)
            let type = try f.string("type", maxLength: 32)
            let request = try parseBody(type: type, fields: &f)
            try f.finish()
            return .success(Envelope(id: id, request: request))
        } catch {
            return .failure(ParseFailure(id: readableID, violation: error))
        }
    }

    private static func parseBody(type: String, fields f: inout Fields) throws(ProtocolViolation) -> Request {
        if type == "hello" {
            if f.has("origin") { throw ProtocolViolation(path: "request.origin", detail: "unknown field") }
            var b = try f.object("body")
            let max = try b.integer("maxChunkBytes", min: 1, max: BridgeProtocol.maxDataBytes)
            try b.finish()
            return .hello(maxChunkBytes: max)
        }
        let known = ["echo", "loopback.open", "stream.write", "stream.read", "stream.close"]
        guard known.contains(type) else { throw ProtocolViolation(path: "request.type", detail: "unknown value") }
        let origin = try f.string("origin", maxLength: 300, matching: originPattern)
        var b = try f.object("body")
        let request: Request
        switch type {
        case "echo":
            request = .echo(origin: origin, data: try b.base64("data", maxBytes: BridgeProtocol.maxDataBytes))
        case "loopback.open":
            request = .loopbackOpen(origin: origin, stream: try stream(&b))
        case "stream.write":
            request = .streamWrite(
                origin: origin, stream: try stream(&b), offset: try b.integer("offset", min: 0, max: maxID),
                data: try b.base64("data", maxBytes: BridgeProtocol.maxDataBytes),
                waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs))
        case "stream.read":
            request = .streamRead(
                origin: origin, stream: try stream(&b), offset: try b.integer("offset", min: 0, max: maxID),
                maxBytes: try b.integer("maxBytes", min: 1, max: BridgeProtocol.maxDataBytes),
                waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs))
        default:
            request = .streamClose(origin: origin, stream: try stream(&b))
        }
        try b.finish()
        return request
    }

    private static func stream(_ b: inout Fields) throws(ProtocolViolation) -> StreamID {
        StreamID(raw: try b.string("stream", maxLength: 32, matching: streamPattern))
    }
}

public struct ParseFailure: Error, Sendable {
    public let id: Int?
    public let violation: ProtocolViolation
}

extension Reply {
    public func encoded() -> Data {
        var object: [String: Any] = ["v": BridgeProtocol.version]
        switch self {
        case let .result(id, body):
            object["id"] = id
            object["type"] = "result"
            object["body"] = body
        case let .error(id, error):
            object["id"] = id
            object["type"] = "error"
            // Messages can quote attacker-chosen field names; the extension rejects messages over 1000 chars.
            object["error"] = ["name": error.name.rawValue, "message": String(error.message.prefix(500))]
        }
        do {
            // Escaped slashes would double the size of base64 data in the worst case, and Safari drops
            // oversized replies silently (ADR 0007).
            return try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        } catch {
            // Bodies are built from strings and integers only; failing here is a programming error.
            preconditionFailure("unencodable reply: \(error)")
        }
    }
}

public enum Origin {
    /// https://w3c.github.io/webappsec-secure-contexts/#is-origin-trustworthy for the http(s) origins the
    /// schema admits. The background checks this too; the app does not rely on it (ADR 0002).
    public static func isPotentiallyTrustworthy(_ origin: String) -> Bool {
        guard let url = URL(string: origin), let scheme = url.scheme, let host = url.host(percentEncoded: false) else {
            return false
        }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "[::1]" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets[0] == "127" && octets.allSatisfy { UInt8($0) != nil }
    }
}
