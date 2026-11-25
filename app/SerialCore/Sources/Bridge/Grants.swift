import Darwin
import Foundation
import os
import SerialCore

private let log = Logger(subsystem: "io.burns.webserial", category: "grants")

/// How long a grant lives (ADR 0009). Session grants are never written to disk and end when the app exits
/// or Safari quits; persistent grants last until revoked.
public enum GrantLifetime: String, Codable, Sendable {
    case session
    case persistent
}

/// Permission for one origin to use one device. Its `id` is the port handle the origin's pages hold.
public struct Grant: Sendable, Hashable, Codable, Identifiable {
    public let id: PortID
    public let origin: String
    public let device: DeviceIdentity
    public var lifetime: GrantLifetime
    /// Shown in the management UI, including while the device is unplugged. Native-only.
    public let deviceName: String
    public let created: Date

    /// What `SerialPort.getInfo()` may reveal: USB vendor and product ID, nothing else (spec).
    public var usbIDs: (vendorID: UInt16, productID: UInt16)? {
        switch device {
        case let .usbSerialNumber(vendor, product, _, _), let .usbLocation(vendor, product, _, _): (vendor, product)
        case .path: nil
        }
    }
}

/// A plain-HTTP origin the user explicitly allowed to use Web Serial (ADR 0002).
public struct InsecureException: Sendable, Hashable, Codable, Identifiable {
    public let origin: String
    public let created: Date
    public var id: String { origin }
}

public struct GrantStoreError: Error, Sendable, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// Grants and insecure-origin exceptions. Persistent entries live in one JSON file (mode 0600, written
/// atomically); session grants stay in memory. Thread-safe; observers are told after every change.
///
/// Mutations that remove permission apply in memory first and stay applied even if saving fails (fail
/// closed); the save error is thrown and kept in `saveProblem` for the UI. Mutations that add permission
/// are rolled back if they cannot be saved.
public final class GrantStore: @unchecked Sendable {
    private struct FileFormat: Codable, Equatable {
        var version: Int
        var grants: [Grant]
        var insecureOrigins: [InsecureException]
    }

    private static let formatVersion = 1

    private let file: URL?
    private let lock = NSLock()
    // Guarded by `lock`.
    private var grantsByID: [PortID: Grant] = [:]
    private var exceptions: [String: InsecureException] = [:]
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private var _loadProblem: String?
    private var _saveProblem: String?

    /// `file` nil keeps everything in memory (tests). A file that cannot be read or fails validation is
    /// moved aside and the store starts empty, which grants nothing; `loadProblem` says what happened.
    public init(file: URL?) {
        self.file = file
        guard let file else { return }
        do {
            guard let data = try Self.readOwnerOnly(file) else { return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(FileFormat.self, from: data)
            try Self.validate(decoded)
            for grant in decoded.grants { grantsByID[grant.id] = grant }
            for exception in decoded.insecureOrigins { exceptions[exception.origin] = exception }
        } catch {
            let aside = file.appendingPathExtension("invalid-\(Int(Date().timeIntervalSince1970))")
            let moved = (try? FileManager.default.moveItem(at: file, to: aside)) != nil
            _loadProblem = "Saved permissions could not be read (\(error)); starting with none."
                + (moved ? " The unreadable file was kept as \(aside.lastPathComponent)." : "")
            log.error("grant store load failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// `<App Group container>/Library/Application Support/WebSerial/permissions.json`.
    public static func defaultFile(appGroup: String) throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw GrantStoreError("no App Group container for \(appGroup)")
        }
        return container.appending(path: "Library/Application Support/WebSerial/permissions.json")
    }

    // MARK: Reading

    /// Grants held only in memory, which end with this process (ADR 0009).
    public var sessionGrantCount: Int {
        lock.withLock { grantsByID.values.count { $0.lifetime == .session } }
    }

    public var loadProblem: String? { lock.withLock { _loadProblem } }
    public var saveProblem: String? { lock.withLock { _saveProblem } }

    public var allGrants: [Grant] {
        lock.withLock { grantsByID.values.sorted { ($0.origin, $0.created) < ($1.origin, $1.created) } }
    }

    public func grants(origin: String) -> [Grant] {
        lock.withLock { grantsByID.values.filter { $0.origin == origin }.sorted { $0.created < $1.created } }
    }

    /// The grant behind a port handle, only if it belongs to `origin`.
    public func grant(_ id: PortID, origin: String) -> Grant? {
        lock.withLock { grantsByID[id].flatMap { $0.origin == origin ? $0 : nil } }
    }

    public var insecureExceptions: [InsecureException] {
        lock.withLock { exceptions.values.sorted { $0.origin < $1.origin } }
    }

    /// Secure contexts always; plain-HTTP origins only with an explicit exception (ADR 0002).
    public func isAllowed(origin: String) -> Bool {
        Origin.isPotentiallyTrustworthy(origin) || lock.withLock { exceptions[origin] != nil }
    }

    // MARK: Changing

    /// Grants `device` to `origin`, or returns the existing grant for that device (upgraded to persistent if
    /// asked), so a page re-selecting a device gets the same port handle.
    @discardableResult
    public func add(origin: String, device: SerialDevice, lifetime: GrantLifetime) throws -> Grant {
        let identity = device.id
        return try mutate(rollbackOnSaveFailure: true) {
            if var existing = grantsByID.values.first(where: { $0.origin == origin && $0.device == identity }) {
                if lifetime == .persistent, existing.lifetime == .session {
                    existing.lifetime = .persistent
                    grantsByID[existing.id] = existing
                }
                return existing
            }
            var id = PortID.random()
            while grantsByID[id] != nil { id = PortID.random() }
            let grant = Grant(
                id: id, origin: origin, device: identity, lifetime: lifetime, deviceName: device.displayName,
                created: Self.now())
            grantsByID[id] = grant
            return grant
        }
    }

    /// Removes one grant. With `origin`, only if the grant belongs to it. Returns the removed grant.
    @discardableResult
    public func revoke(_ id: PortID, origin: String? = nil) throws -> Grant? {
        try mutate(rollbackOnSaveFailure: false) {
            guard let grant = grantsByID[id], origin == nil || grant.origin == origin else { return nil }
            grantsByID[id] = nil
            return grant
        }
    }

    /// Ends every session grant (app or Safari session over).
    public func clearSessionGrants() {
        // Session grants are not on disk, so this cannot fail to save.
        try? mutate(rollbackOnSaveFailure: false) {
            grantsByID = grantsByID.filter { $0.value.lifetime == .persistent }
        }
    }

    /// Adds a plain-HTTP exception. `origin` must be a serialized http origin that is not already
    /// potentially trustworthy (those never need one).
    public func addInsecureException(_ origin: String) throws {
        guard Origin.isWellFormed(origin), origin.hasPrefix("http://"), !Origin.isPotentiallyTrustworthy(origin) else {
            throw GrantStoreError("\(origin) is not a plain-HTTP origin")
        }
        try mutate(rollbackOnSaveFailure: true) {
            if exceptions[origin] == nil { exceptions[origin] = InsecureException(origin: origin, created: Self.now()) }
        }
    }

    public func removeInsecureException(_ origin: String) throws {
        try mutate(rollbackOnSaveFailure: false) {
            exceptions[origin] = nil
        }
    }

    // MARK: Observing

    /// Calls `handler` on an arbitrary thread after every change. Returns a token for `removeObserver`.
    public func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.withLock { observers[token] = handler }
        return token
    }

    public func removeObserver(_ token: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: token) }
    }

    // MARK: Persistence

    private func mutate<T>(rollbackOnSaveFailure: Bool, _ change: () throws -> T) throws -> T {
        let (result, saveError, notify): (T, Error?, [@Sendable () -> Void]) = try lock.withLock {
            let before = (grantsByID, exceptions)
            let result = try change()
            var saveError: Error?
            if file != nil, persistentSnapshot(grantsByID, exceptions) != persistentSnapshot(before.0, before.1) {
                do {
                    try save()
                    _saveProblem = nil
                } catch {
                    saveError = error
                    if rollbackOnSaveFailure {
                        (grantsByID, exceptions) = before
                    } else {
                        _saveProblem = "Could not save permission changes (\(error)). Removed permissions may return after WebSerial restarts."
                    }
                }
            }
            return (result, saveError, Array(observers.values))
        }
        for observer in notify { observer() }
        if let saveError {
            log.error("grant store save failed: \(String(describing: saveError), privacy: .public)")
            throw saveError
        }
        return result
    }

    private func persistentSnapshot(_ grants: [PortID: Grant], _ exceptions: [String: InsecureException]) -> FileFormat {
        FileFormat(
            version: Self.formatVersion,
            grants: grants.values.filter { $0.lifetime == .persistent }.sorted { $0.id.raw < $1.id.raw },
            insecureOrigins: exceptions.values.sorted { $0.origin < $1.origin })
    }

    /// Called with `lock` held.
    private func save() throws {
        guard let file else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try Self.writeOwnerOnly(try encoder.encode(persistentSnapshot(grantsByID, exceptions)), to: file)
    }

    /// Whole seconds, so timestamps survive the ISO 8601 round trip through the file unchanged.
    private static func now() -> Date {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }

    private static func validate(_ f: FileFormat) throws {
        guard f.version == formatVersion else { throw GrantStoreError("unsupported version \(f.version)") }
        var seen = Set<PortID>()
        var pairs = Set<String>()
        for g in f.grants {
            guard Origin.isWellFormed(g.origin), g.lifetime == .persistent, seen.insert(g.id).inserted,
                  pairs.insert("\(g.origin) \(g.device)").inserted
            else { throw GrantStoreError("invalid grant entry") }
        }
        for e in f.insecureOrigins where !Origin.isWellFormed(e.origin) || !e.origin.hasPrefix("http://") {
            throw GrantStoreError("invalid insecure-origin entry")
        }
    }

    /// Reads `file` if it exists, refusing symlinks and files owned by someone else, and tightening the mode
    /// to 0600 if it was looser.
    private static func readOwnerOnly(_ file: URL) throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw GrantStoreError("open: \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw GrantStoreError("fstat: \(String(cString: strerror(errno)))") }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw GrantStoreError("not a regular file owned by this user")
        }
        if info.st_mode & 0o777 != 0o600 {
            log.notice("tightening permissions file mode to 0600")
            guard fchmod(fd, 0o600) == 0 else { throw GrantStoreError("fchmod: \(String(cString: strerror(errno)))") }
        }
        return try handle.readToEnd() ?? Data()
    }

    /// Atomic replace: a fresh 0600 temporary file in the same directory, fsync, rename over `file`.
    static func writeOwnerOnly(_ data: Data, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw GrantStoreError("create: \(String(cString: strerror(errno)))") }
        var renamed = false
        defer { if !renamed { unlink(temporary.path) } }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            // umask may only remove bits; set the mode explicitly anyway.
            guard fchmod(fd, 0o600) == 0 else { throw GrantStoreError("fchmod: \(String(cString: strerror(errno)))") }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        }
        guard rename(temporary.path, file.path) == 0 else {
            throw GrantStoreError("rename: \(String(cString: strerror(errno)))")
        }
        renamed = true
    }
}
