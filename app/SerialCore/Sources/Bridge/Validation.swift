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
