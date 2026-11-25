import Darwin
import Foundation

/// A request the schema rejects. Carries the request id when it could be read, so the reply can be routed.
public struct ProtocolViolation: Error, Equatable, Sendable {
    public let path: String
    public let detail: String
    public var message: String { "\(path): \(detail)" }
}

/// Strict reader over `JSONSerialization` output: unknown keys, wrong types and out-of-range values throw.
struct Fields {
    private let dict: [String: Any]
    private let path: String
    private var consumed: Set<String> = []

    init(_ value: Any?, path: String) throws(ProtocolViolation) {
        guard let dict = value as? [String: Any] else {
            throw ProtocolViolation(path: path, detail: "expected object")
        }
        self.dict = dict
        self.path = path
    }

    private mutating func take(_ key: String) throws(ProtocolViolation) -> Any {
        guard let value = dict[key] else { throw ProtocolViolation(path: "\(path).\(key)", detail: "missing field") }
        consumed.insert(key)
        return value
    }

    func has(_ key: String) -> Bool { dict[key] != nil }

    mutating func integer(_ key: String, min: Int, max: Int) throws(ProtocolViolation) -> Int {
        let value = try take(key)
        let p = "\(path).\(key)"
        // JSONSerialization yields NSNumber for both numbers and booleans; reject booleans and non-integers.
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !CFNumberIsFloatType(n) else {
            throw ProtocolViolation(path: p, detail: "expected integer")
        }
        let i = n.int64Value
        guard n == NSNumber(value: i), i >= Int64(min), i <= Int64(max) else {
            throw ProtocolViolation(path: p, detail: "out of range [\(min), \(max)]")
        }
        return Int(i)
    }

    mutating func string(_ key: String, maxLength: Int, matching pattern: Regex<Substring>? = nil) throws(ProtocolViolation) -> String {
        let p = "\(path).\(key)"
        guard let s = try take(key) as? String else { throw ProtocolViolation(path: p, detail: "expected string") }
        guard s.utf8.count <= maxLength else { throw ProtocolViolation(path: p, detail: "longer than \(maxLength)") }
        if let pattern, (try? pattern.wholeMatch(in: s)) == nil {
            throw ProtocolViolation(path: p, detail: "malformed")
        }
        return s
    }

    mutating func optionalInteger(_ key: String, min: Int, max: Int) throws(ProtocolViolation) -> Int? {
        has(key) ? try integer(key, min: min, max: max) : nil
    }

    mutating func boolean(_ key: String) throws(ProtocolViolation) -> Bool {
        let value = try take(key)
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
            throw ProtocolViolation(path: "\(path).\(key)", detail: "expected boolean")
        }
        return n.boolValue
    }

    mutating func optionalBoolean(_ key: String) throws(ProtocolViolation) -> Bool? {
        has(key) ? try boolean(key) : nil
    }

    /// One of a fixed set of strings, mapped to a value.
    mutating func choice<T>(_ key: String, _ options: [String: T]) throws(ProtocolViolation) -> T {
        let s = try string(key, maxLength: 32)
        guard let value = options[s] else { throw ProtocolViolation(path: "\(path).\(key)", detail: "unknown value") }
        return value
    }

    mutating func integerChoice<T>(_ key: String, _ options: [Int: T]) throws(ProtocolViolation) -> T {
        let i = try integer(key, min: Int.min, max: Int.max)
        guard let value = options[i] else { throw ProtocolViolation(path: "\(path).\(key)", detail: "unknown value") }
        return value
    }

    /// An array of objects, each read by `element` (which must call `finish()`).
    mutating func objects<T>(
        _ key: String, maxCount: Int, _ element: (inout Fields) throws(ProtocolViolation) -> T
    ) throws(ProtocolViolation) -> [T] {
        let p = "\(path).\(key)"
        guard let array = try take(key) as? [Any] else { throw ProtocolViolation(path: p, detail: "expected array") }
        guard array.count <= maxCount else { throw ProtocolViolation(path: p, detail: "more than \(maxCount) elements") }
        var out: [T] = []
        for (i, item) in array.enumerated() {
            var f = try Fields(item, path: "\(p)[\(i)]")
            out.append(try element(&f))
        }
        return out
    }

    mutating func literal(_ key: String, _ expected: Int) throws(ProtocolViolation) {
        let got = try integer(key, min: Int.min, max: Int.max)
        guard got == expected else { throw ProtocolViolation(path: "\(path).\(key)", detail: "expected \(expected)") }
    }

    mutating func base64(_ key: String, maxBytes: Int) throws(ProtocolViolation) -> Data {
        let p = "\(path).\(key)"
        let s = try string(key, maxLength: (maxBytes + 2) / 3 * 4)
        // Foundation's decoder is strict by default (no whitespace or unknown characters); also require padding.
        guard s.utf8.count % 4 == 0, let data = Data(base64Encoded: s) else {
            throw ProtocolViolation(path: p, detail: "malformed base64")
        }
        guard data.count <= maxBytes else { throw ProtocolViolation(path: p, detail: "more than \(maxBytes) bytes") }
        return data
    }

    mutating func object(_ key: String) throws(ProtocolViolation) -> Fields {
        try Fields(take(key), path: "\(path).\(key)")
    }

    /// Call after reading every expected field.
    func finish() throws(ProtocolViolation) {
        if let extra = dict.keys.sorted().first(where: { !consumed.contains($0) }) {
            throw ProtocolViolation(path: "\(path).\(extra)", detail: "unknown field")
        }
    }
}

/// JSONSerialization keeps the first of two equal keys in an object; JavaScript's JSON.parse keeps the last.
/// Nothing on the relay path can produce a duplicate (every hop serializes a dictionary), so one means a
/// hand-made message whose meaning depends on the parser. Rejected rather than guessed (ADR 0013).
enum DuplicateKeys {
    /// `json` must already have parsed: this scanner assumes well-formed JSON.
    static func check(_ json: Data) throws(ProtocolViolation) {
        let duplicate: String? = json.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            // One entry per open container: the keys seen so far for an object, nil for an array.
            var stack: [Set<String>?] = []
            var expectingKey = false
            var i = 0
            while i < bytes.count {
                switch bytes[i] {
                case UInt8(ascii: "{"):
                    stack.append([])
                    expectingKey = true
                case UInt8(ascii: "["):
                    stack.append(nil)
                    expectingKey = false
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    stack.removeLast()
                    expectingKey = false
                case UInt8(ascii: ","):
                    expectingKey = stack.last.map { $0 != nil } ?? false
                case UInt8(ascii: ":"):
                    expectingKey = false
                case UInt8(ascii: "\""):
                    // Strings are most of a request (base64 data): find their end with memchr, not byte by byte.
                    let start = i + 1
                    var escaped = false
                    var end = start
                    while true {
                        guard let q = memchr(raw.baseAddress! + end, Int32(UInt8(ascii: "\"")), bytes.count - end) else {
                            end = bytes.count
                            break
                        }
                        end = raw.baseAddress!.distance(to: UnsafeRawPointer(q))
                        var backslashes = 0
                        while end - backslashes - 1 >= start, bytes[end - backslashes - 1] == UInt8(ascii: "\\") { backslashes += 1 }
                        if backslashes > 0 { escaped = true }
                        if backslashes % 2 == 0 { break }
                        end += 1
                    }
                    if !escaped, memchr(raw.baseAddress! + start, Int32(UInt8(ascii: "\\")), end - start) != nil { escaped = true }
                    i = end
                    if expectingKey, var keys = stack.last ?? nil {
                        let rawKey = UnsafeBufferPointer(rebasing: bytes[start..<i])
                        let key = escaped ? unescape(rawKey) : String(decoding: rawKey, as: UTF8.self)
                        if !keys.insert(key).inserted { return key }
                        stack[stack.count - 1] = keys
                    }
                default:
                    break
                }
                i += 1
            }
            return nil
        }
        if let duplicate {
            throw ProtocolViolation(path: "request", detail: "duplicate key \(duplicate.truncatedUTF16(64))")
        }
    }

    private static func unescape(_ raw: UnsafeBufferPointer<UInt8>) -> String {
        var quoted = Data([UInt8(ascii: "\"")])
        quoted.append(contentsOf: raw)
        quoted.append(UInt8(ascii: "\""))
        return (try? JSONSerialization.jsonObject(with: quoted, options: .fragmentsAllowed)) as? String ?? String(decoding: raw, as: UTF8.self)
    }
}
