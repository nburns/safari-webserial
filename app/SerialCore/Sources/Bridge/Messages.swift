import Foundation
import SerialCore

/// Bridge protocol (docs/protocol.md). Mirrors extension/src/protocol; keep the two in lockstep.
public enum BridgeProtocol {
    public static let version = 6
    /// Most ports one serial.watch may list as known.
    public static let maxKnownPorts = 256
    /// Most filters one requestPort may carry; far more than any real page needs.
    public static let maxFilters = 64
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

/// 128-bit id the polyfill picks for one requestPort call, so resends attach to the same chooser.
public struct RequestID: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    public var description: String { raw }
}

/// The handle a page holds for a granted port: random per grant (so per origin), never derived from the
/// device, so it cannot be correlated across origins (ADR 0009).
public struct PortID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: String
    public var description: String { raw }

    init(raw: String) {
        self.raw = raw
    }

    static func random() -> PortID { PortID(raw: randomHexID()) }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard (try? hexIDPattern.wholeMatch(in: raw)) != nil else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "malformed port id"))
        }
        self.raw = raw
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }
}

/// Web Serial `SerialPortFilter` restricted to USB (Bluetooth service class filters are not supported).
public struct PortFilter: Hashable, Sendable {
    public let vendorID: UInt16
    public let productID: UInt16?

    public init(vendorID: UInt16, productID: UInt16? = nil) {
        self.vendorID = vendorID
        self.productID = productID
    }
}

public enum Request: Equatable, Sendable {
    /// The page origin behind the request; nil for the extension's own requests (hello, config, and the
    /// popup's `ui.*`, which never act for a page).
    public var origin: String? {
        switch self {
        case .hello, .config, .uiState, .uiRevoke, .uiAddException, .uiRemoveException, .chooserOpen, .chooserPoll,
             .chooserSelect, .chooserCancel:
            nil
        case let .echo(origin, _), let .loopbackOpen(origin, _), let .streamClose(origin, _): origin
        case let .streamWrite(origin, _, _, _, _, _), let .streamRead(origin, _, _, _, _, _): origin
        case let .requestPort(origin, _, _, _), let .getPorts(origin), let .forget(origin, _): origin
        case let .portOpen(origin, _, _, _), let .portClose(origin, _): origin
        case let .portSetSignals(origin, _, _), let .portGetSignals(origin, _): origin
        case let .portFlushInput(origin, _), let .portFlushOutput(origin, _, _), let .portDrain(origin, _, _, _): origin
        case let .watch(origin, _, _): origin
        }
    }

    case hello(maxChunkBytes: Int)
    case config
    case echo(origin: String, data: Data)
    case loopbackOpen(origin: String, stream: StreamID)
    /// `read`: a read riding on this write (docs/protocol.md, "Write with read"); `waitMs` then holds the read.
    case streamWrite(origin: String, stream: StreamID, offset: Int, data: Data, waitMs: Int, read: ReadRequest?)
    /// `errorsSeen`: how many receive errors the reader has consumed (docs/protocol.md, "Receive errors").
    case streamRead(origin: String, stream: StreamID, offset: Int, maxBytes: Int, waitMs: Int, errorsSeen: Int)
    case streamClose(origin: String, stream: StreamID)
    case requestPort(origin: String, request: RequestID, filters: [PortFilter], waitMs: Int)
    case getPorts(origin: String)
    case forget(origin: String, port: PortID)
    case portOpen(origin: String, port: PortID, stream: StreamID, options: SerialOptions)
    case portClose(origin: String, port: PortID)
    case portSetSignals(origin: String, port: PortID, signals: OutputSignals)
    case portGetSignals(origin: String, port: PortID)
    /// Discards received bytes and receive errors not yet read (`readable.cancel()`).
    case portFlushInput(origin: String, port: PortID)
    /// Discards output not yet transmitted (`writable.abort()`); the page will never send bytes before `offset`.
    case portFlushOutput(origin: String, port: PortID, offset: Int)
    /// Held until every byte before `offset` has been transmitted (`writable.close()`).
    case portDrain(origin: String, port: PortID, offset: Int, waitMs: Int)
    /// Held until the origin's available ports differ from `known` (connect/disconnect events).
    case watch(origin: String, known: [PortID: WatchedState], waitMs: Int)

    // Extension UI (the toolbar popup; ADR 0011). The background accepts these only from the popup.
    case uiState
    case uiRevoke(port: PortID)
    case uiAddException(origin: String)
    case uiRemoveException(origin: String)
    /// `origin` names the pending requestPort to show; it is not the requester of this message.
    case chooserOpen(origin: String)
    case chooserPoll(session: ChooserToken)
    case chooserSelect(session: ChooserToken, device: String, remember: Bool)
    case chooserCancel(session: ChooserToken)
}

/// What serial.watch tracks per granted port: device present, and how often it has come back.
/// The read half of a write-with-read: the same fields as `stream.read` minus the stream and hold.
public struct ReadRequest: Hashable, Sendable {
    public let offset: Int
    public let maxBytes: Int
    public let errorsSeen: Int

    public init(offset: Int, maxBytes: Int, errorsSeen: Int) {
        self.offset = offset
        self.maxBytes = maxBytes
        self.errorsSeen = errorsSeen
    }
}

public struct WatchedState: Hashable, Sendable {
    public let epoch: Int
    public let connected: Bool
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
nonisolated(unsafe) let hexIDPattern = #/[0-9a-f]{32}/#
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
        do throws(ProtocolViolation) {
            try DuplicateKeys.check(json)
        } catch {
            return .failure(ParseFailure(id: nil, violation: error))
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
        if let request = try parseOwnBody(type: type, fields: &f) { return request }
        switch type {
        case "echo", "loopback.open", "stream.write", "stream.read", "stream.close", "serial.requestPort",
             "serial.getPorts", "serial.watch", "port.forget", "port.open", "port.close", "port.setSignals",
             "port.getSignals", "port.flushInput", "port.flushOutput", "port.drain":
            break
        default:
            throw ProtocolViolation(path: "request.type", detail: "unknown value")
        }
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
                waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs),
                read: b.has("read") ? try readRequest(b.object("read")) : nil)
        case "stream.read":
            request = .streamRead(
                origin: origin, stream: try stream(&b), offset: try b.integer("offset", min: 0, max: maxID),
                maxBytes: try b.integer("maxBytes", min: 1, max: BridgeProtocol.maxDataBytes),
                waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs),
                errorsSeen: try b.optionalInteger("errorsSeen", min: 0, max: maxID) ?? 0)
        case "stream.close":
            request = .streamClose(origin: origin, stream: try stream(&b))
        case "serial.requestPort":
            request = .requestPort(
                origin: origin, request: RequestID(raw: try b.string("request", maxLength: 32, matching: hexIDPattern)),
                filters: try b.objects("filters", maxCount: BridgeProtocol.maxFilters, filter),
                waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs))
        case "serial.getPorts":
            request = .getPorts(origin: origin)
        case "serial.watch":
            let entries = try b.objects("known", maxCount: BridgeProtocol.maxKnownPorts, knownPort)
            let known = Dictionary(entries, uniquingKeysWith: { first, _ in first })
            guard known.count == entries.count else { throw ProtocolViolation(path: "request.body.known", detail: "duplicate port") }
            request = .watch(origin: origin, known: known, waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs))
        case "port.flushInput":
            request = .portFlushInput(origin: origin, port: try port(&b))
        case "port.flushOutput":
            request = .portFlushOutput(origin: origin, port: try port(&b), offset: try b.integer("offset", min: 0, max: maxID))
        case "port.drain":
            request = .portDrain(
                origin: origin, port: try port(&b), offset: try b.integer("offset", min: 0, max: maxID),
                waitMs: try b.integer("waitMs", min: 0, max: BridgeProtocol.maxWaitMs))
        case "port.forget":
            request = .forget(origin: origin, port: try port(&b))
        case "port.open":
            request = .portOpen(origin: origin, port: try port(&b), stream: try stream(&b), options: try options(&b))
        case "port.close":
            request = .portClose(origin: origin, port: try port(&b))
        case "port.setSignals":
            let port = try port(&b)
            let signals = OutputSignals(
                dataTerminalReady: try b.optionalBoolean("dataTerminalReady"),
                requestToSend: try b.optionalBoolean("requestToSend"),
                break: try b.optionalBoolean("break"))
            // Spec: setSignals({}) is a TypeError; the polyfill rejects it first, so reaching here is a bug.
            guard signals != OutputSignals() else { throw ProtocolViolation(path: "request.body", detail: "no signals") }
            request = .portSetSignals(origin: origin, port: port, signals: signals)
        default:
            request = .portGetSignals(origin: origin, port: try port(&b))
        }
        try b.finish()
        return request
    }

    /// The extension's own requests: no envelope origin, since no page is behind them.
    private static func parseOwnBody(type: String, fields f: inout Fields) throws(ProtocolViolation) -> Request? {
        let own = ["hello", "config", "ui.state", "ui.revoke", "ui.exception.add", "ui.exception.remove",
                   "ui.chooser.open", "ui.chooser.poll", "ui.chooser.select", "ui.chooser.cancel"]
        guard own.contains(type) else { return nil }
        if f.has("origin") { throw ProtocolViolation(path: "request.origin", detail: "unknown field") }
        var b = try f.object("body")
        let request: Request
        switch type {
        case "hello": request = .hello(maxChunkBytes: try b.integer("maxChunkBytes", min: 1, max: BridgeProtocol.maxDataBytes))
        case "config": request = .config
        case "ui.state": request = .uiState
        case "ui.revoke": request = .uiRevoke(port: try port(&b))
        case "ui.exception.add": request = .uiAddException(origin: try b.string("origin", maxLength: 300, matching: originPattern))
        case "ui.exception.remove": request = .uiRemoveException(origin: try b.string("origin", maxLength: 300, matching: originPattern))
        case "ui.chooser.open": request = .chooserOpen(origin: try b.string("origin", maxLength: 300, matching: originPattern))
        case "ui.chooser.poll": request = .chooserPoll(session: try session(&b))
        case "ui.chooser.select":
            request = .chooserSelect(
                session: try session(&b), device: try b.string("device", maxLength: 32, matching: hexIDPattern),
                remember: try b.boolean("remember"))
        default: request = .chooserCancel(session: try session(&b))
        }
        try b.finish()
        return request
    }

    private static func session(_ b: inout Fields) throws(ProtocolViolation) -> ChooserToken {
        ChooserToken(raw: try b.string("session", maxLength: 32, matching: hexIDPattern))
    }

    private static func stream(_ b: inout Fields) throws(ProtocolViolation) -> StreamID {
        StreamID(raw: try b.string("stream", maxLength: 32, matching: hexIDPattern))
    }

    private static func port(_ b: inout Fields) throws(ProtocolViolation) -> PortID {
        PortID(raw: try b.string("port", maxLength: 32, matching: hexIDPattern))
    }

    private static func readRequest(_ f: Fields) throws(ProtocolViolation) -> ReadRequest {
        var f = f
        let read = ReadRequest(
            offset: try f.integer("offset", min: 0, max: maxID),
            maxBytes: try f.integer("maxBytes", min: 1, max: BridgeProtocol.maxDataBytes),
            errorsSeen: try f.optionalInteger("errorsSeen", min: 0, max: maxID) ?? 0)
        try f.finish()
        return read
    }

    private static func knownPort(_ f: inout Fields) throws(ProtocolViolation) -> (PortID, WatchedState) {
        let id = PortID(raw: try f.string("port", maxLength: 32, matching: hexIDPattern))
        let state = WatchedState(epoch: try f.integer("epoch", min: 0, max: maxID), connected: try f.boolean("connected"))
        try f.finish()
        return (id, state)
    }

    /// Spec: a filter needs usbVendorId; usbProductId alone, or an empty filter, is a TypeError page-side.
    private static func filter(_ f: inout Fields) throws(ProtocolViolation) -> PortFilter {
        let vendor = try f.integer("usbVendorId", min: 0, max: Int(UInt16.max))
        let product = try f.optionalInteger("usbProductId", min: 0, max: Int(UInt16.max))
        try f.finish()
        return PortFilter(vendorID: UInt16(vendor), productID: product.map { UInt16($0) })
    }

    /// Every option is explicit on the wire; the polyfill applies the spec defaults.
    private static func options(_ b: inout Fields) throws(ProtocolViolation) -> SerialOptions {
        SerialOptions(
            baudRate: try b.integer("baudRate", min: 1, max: Int(UInt32.max)),
            dataBits: try b.integerChoice("dataBits", [7: .seven, 8: .eight]),
            stopBits: try b.integerChoice("stopBits", [1: .one, 2: .two]),
            parity: try b.choice("parity", ["none": .none, "even": .even, "odd": .odd]),
            flowControl: try b.choice("flowControl", ["none": .none, "hardware": .hardware]))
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
            object["error"] = ["name": error.name.rawValue, "message": error.message.truncatedUTF16(500)]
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
    /// A serialized http(s) origin in the form the extension sends (`URL.origin`).
    public static func isWellFormed(_ origin: String) -> Bool {
        origin.utf8.count <= 300 && (try? originPattern.wholeMatch(in: origin)) != nil
    }

    /// Turns what a user types for an insecure-origin exception ("homeassistant.local:8123",
    /// "http://ha.lan:8123/dashboard") into a serialized http origin, or nil if it is not a plain-HTTP
    /// origin that needs one (https and loopback origins are already secure contexts).
    public static func insecureOrigin(fromUserInput input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        guard let components = URLComponents(string: text), components.scheme?.lowercased() == "http",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil
        else { return nil }
        var origin = "http://" + host
        if let port = components.port, port != 80 {
            guard (1...65535).contains(port) else { return nil }
            origin += ":\(port)"
        }
        guard isWellFormed(origin), !isPotentiallyTrustworthy(origin) else { return nil }
        return origin
    }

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

/// The XPC peer a request came through: the appex process serving one browser (ADR 0013). Used only to
/// close a quitting browser's streams promptly, never for access decisions.
public struct ClientID: Hashable, Sendable {
    public let pid: Int32

    public init(pid: Int32) {
        self.pid = pid
    }

    /// Requests made in-process (tests).
    public static let local = ClientID(pid: 0)
}

extension String {
    /// At most `limit` UTF-16 code units, the unit JavaScript's `length` counts, never splitting a surrogate
    /// pair. `prefix(_:)` counts grapheme clusters, which a single combining-mark cluster can stretch to
    /// any length.
    func truncatedUTF16(_ limit: Int) -> String {
        guard utf16.count > limit else { return self }
        var end = utf16.index(utf16.startIndex, offsetBy: limit)
        while end > utf16.startIndex, String.Index(end, within: unicodeScalars) == nil { end = utf16.index(before: end) }
        return String(String.UnicodeScalarView(unicodeScalars[..<end]))
    }
}
