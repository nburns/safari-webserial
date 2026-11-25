import Darwin
import Foundation
import SerialCore
import TestSupport
import Testing
@testable import Bridge

// M3 security invariants, tested adversarially against the service the XPC listener serves (ADR 0009):
// no device enumeration without a grant, no cross-origin leakage, revocation reaches live connections,
// insecure origins need an explicit exception, the chooser shows and accepts only filtered devices.

private let originA = "https://a.example"
private let originB = "https://b.example"

private func usbDevice(
    _ path: String, registryID: UInt64, vendor: UInt16 = 0x10C4, product: UInt16 = 0xEA60, serial: String? = "0001"
) -> SerialDevice {
    SerialDevice(path: path, registryID: registryID, usb: USBDeviceInfo(
        vendorID: vendor, productID: product, serialNumber: serial, manufacturer: "Silicon Labs",
        product: "CP2102 USB to UART Bridge Controller", interfaceNumber: 0, locationID: 0x0110_0000))
}

private func hexID(_ c: Character) -> String { String(repeating: c, count: 32) }

/// A chooser driven by the test: answers with `answer`, records what it was asked, notices cancellation.
private final class ScriptedChooser: PortChooser, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [ChooserRequest] = []
    private var _cancellations = 0
    private let answer: @Sendable (ChooserRequest) async -> ChooserOutcome

    init(_ answer: @escaping @Sendable (ChooserRequest) async -> ChooserOutcome) {
        self.answer = answer
    }

    var requests: [ChooserRequest] { lock.withLock { _requests } }
    var cancellations: Int { lock.withLock { _cancellations } }

    func choose(_ request: ChooserRequest) async -> ChooserOutcome {
        lock.withLock { _requests.append(request) }
        return await withTaskCancellationHandler {
            await answer(request)
        } onCancel: {
            lock.withLock { _cancellations += 1 }
        }
    }

    /// Picks the first device matching the request.
    static func picking(_ devices: StaticDevices, lifetime: GrantLifetime = .session) -> ScriptedChooser {
        ScriptedChooser { request in
            guard let device = devices.devices.first(where: { $0.matches(request.filters) }) else { return .cancelled }
            return .selected(device, lifetime)
        }
    }

    /// Never answers until cancelled.
    static func waitingForever() -> ScriptedChooser {
        ScriptedChooser { _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return .cancelled
        }
    }
}

private struct Harness {
    let service: BridgeService
    let grants: GrantStore
    let devices: StaticDevices

    init(chooser: (StaticDevices) -> any PortChooser, devices: [SerialDevice] = [], limits: BridgeService.Limits = Harness.limits()) {
        grants = GrantStore(file: nil)
        self.devices = StaticDevices(devices)
        service = BridgeService(limits: limits, environment: .init(grants: grants, devices: self.devices, chooser: chooser(self.devices)))
    }

    static func limits() -> BridgeService.Limits {
        var l = BridgeService.Limits()
        l.maxWaitMs = 2000
        return l
    }

    func send(_ type: String, origin: String? = originA, id: Int = 1, _ body: [String: Any]) async -> Decoded {
        await call(service, request(type, id: id, origin: origin, body))
    }

    func requestPort(origin: String = originA, request id: String = hexID("1"), filters: [[String: Any]] = [], waitMs: Int = 1000) async -> Decoded {
        await send("serial.requestPort", origin: origin, ["request": id, "filters": filters, "waitMs": waitMs])
    }

    func ports(origin: String = originA) async -> [[String: Any]] {
        (await send("serial.getPorts", origin: origin, [:])).body?["ports"] as? [[String: Any]] ?? []
    }

    func open(_ port: String, stream: String = hexID("e"), origin: String = originA) async -> Decoded {
        await send("port.open", origin: origin, [
            "port": port, "stream": stream, "baudRate": 115_200, "dataBits": 8, "stopBits": 1, "parity": "none",
            "flowControl": "none",
        ])
    }

    func read(stream: String = hexID("e"), origin: String = originA, offset: Int = 0, waitMs: Int = 0) async -> Decoded {
        await send("stream.read", origin: origin, ["stream": stream, "offset": offset, "maxBytes": 4096, "waitMs": waitMs])
    }
}

private func granted(_ reply: Decoded) -> String? {
    reply.body?["status"] as? String == "granted" ? reply.body?["port"] as? String : nil
}

/// Opens the far end of a PTY pair as a plain port, to talk to what the bridge opened.
private func peer(_ path: String) async throws -> SerialPort {
    try await SerialPort.open(path: path, options: SerialOptions(baudRate: 115_200))
}

@Suite struct NoEnumerationWithoutGrant {
    @Test func freshOriginSeesNoPortsEvenWithDevicesPresent() async {
        let h = Harness(chooser: { _ in CancellingChooser() }, devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.ports().isEmpty)
        // A dismissed chooser grants nothing.
        #expect(await h.requestPort().errorName == "NotFoundError")
        #expect(await h.ports().isEmpty)
        #expect(h.grants.allGrants.isEmpty)
    }

    @Test func guessedPortHandlesAreRejected() async {
        let h = Harness(chooser: { _ in CancellingChooser() }, devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.open(hexID("0")).errorName == "NotFoundError")
        #expect(await h.send("port.getSignals", ["port": hexID("0")]).errorName == "InvalidStateError")
        #expect(await h.send("port.forget", ["port": hexID("0")]).errorName == nil)
    }

    @Test func grantRevealsOnlyHandleAndUSBIDs() async {
        let device = usbDevice("/dev/cu.usbserial-SECRET", registryID: 7, serial: "SERIAL-SECRET")
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [device])
        let raw = String(decoding: await h.service.handle(request(
            "serial.requestPort", origin: originA, ["request": hexID("1"), "filters": [], "waitMs": 1000])), as: UTF8.self)
        #expect(!raw.contains("SECRET"))
        #expect(!raw.contains("/dev/"))
        let reply = try! JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
        let body = reply["body"] as! [String: Any]
        #expect(Set(body.keys) == ["status", "port", "info"])
        #expect(body["info"] as? [String: Int] == ["usbVendorId": 0x10C4, "usbProductId": 0xEA60])
        let listed = await h.ports()
        #expect(listed.count == 1)
        #expect(listed.first?["port"] as? String == body["port"] as? String)
    }

    @Test func getPortsOmitsGrantedButUnpluggedDevices() async {
        let device = usbDevice("/dev/cu.x", registryID: 1)
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [device])
        #expect(granted(await h.requestPort()) != nil)
        h.devices.set([])
        #expect(await h.ports().isEmpty)
        // Replugged (new registry entry, same identity): available again under the same handle.
        h.devices.set([usbDevice("/dev/cu.x", registryID: 2)])
        #expect(await h.ports().count == 1)
    }

    @Test func chooserIsAskedWithTheBrowserAssertedOriginAndFilters() async {
        let chooser = ScriptedChooser { _ in .cancelled }
        let h = Harness(chooser: { _ in chooser })
        _ = await h.requestPort(origin: originB, filters: [["usbVendorId": 0x2341, "usbProductId": 0x43]])
        #expect(chooser.requests == [ChooserRequest(origin: originB, filters: [PortFilter(vendorID: 0x2341, productID: 0x43)])])
    }

    @Test func filterOutsideChoiceIsNotGranted() async {
        // A chooser (or a bug in one) returning a device the filters exclude must not produce a grant.
        let other = usbDevice("/dev/cu.other", registryID: 2, vendor: 0x0403, product: 0x6001)
        let h = Harness(chooser: { _ in ScriptedChooser { _ in .selected(other, .session) } }, devices: [other])
        #expect(await h.requestPort(filters: [["usbVendorId": 0x10C4]]).errorName == "NotFoundError")
        #expect(h.grants.allGrants.isEmpty)
    }

    @Test(arguments: [
        #"[{}]"#, #"[{"usbProductId": 1}]"#, #"[{"usbVendorId": 70000}]"#, #"[{"usbVendorId": 1, "bluetoothServiceClassId": "x"}]"#,
        #"{"usbVendorId": 1}"#,
    ])
    func malformedFiltersAreSchemaErrors(filters: String) async {
        let h = Harness(chooser: { _ in CancellingChooser() })
        let parsed = try! JSONSerialization.jsonObject(with: Data(filters.utf8), options: .fragmentsAllowed)
        let reply = await h.send("serial.requestPort", ["request": hexID("1"), "filters": parsed, "waitMs": 0])
        #expect(reply.errorName == "DataError")
    }
}

@Suite struct NoCrossOriginLeakage {
    @Test func grantsAndHandlesAreScopedToTheirOrigin() async {
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [usbDevice("/dev/cu.x", registryID: 1)])
        guard let portA = granted(await h.requestPort(origin: originA)) else {
            Issue.record("no grant")
            return
        }
        #expect(await h.ports(origin: originB).isEmpty)
        #expect(await h.open(portA, origin: originB).errorName == "NotFoundError")
        #expect(await h.send("port.forget", origin: originB, ["port": portA]).errorName == nil)
        #expect(await h.ports(origin: originA).count == 1, "another origin's forget must not revoke")
        // The same device granted to B gets an unrelated handle: handles cannot correlate origins.
        let portB = granted(await h.requestPort(origin: originB))
        #expect(portB != nil && portB != portA)
    }

    @Test func liveConnectionIsInvisibleToOtherOrigins() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        #expect(await h.read(origin: originB).errorName == "InvalidStateError")
        #expect(await h.send("port.close", origin: originB, ["port": port]).errorName == nil)
        #expect(await h.send("port.getSignals", origin: originB, ["port": port]).errorName == "InvalidStateError")
        #expect(await h.service.connectedPorts.count == 1, "another origin's close must not close it")
        // Same-origin second open (another tab) is refused while it is open.
        #expect(await h.open(port, stream: hexID("f")).errorName == "InvalidStateError")
        _ = await h.send("port.close", ["port": port])
    }
}

@Suite struct Revocation {
    @Test(arguments: ["revoke", "forget", "storeOnly", "exception", "session"])
    func revocationEndsALiveConnection(path: String) async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let origin = path == "exception" ? "http://ha.lan:8123" : originA
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [usbDevice(pty.first, registryID: 1)])
        if path == "exception" { try h.grants.addInsecureException(origin) }
        let port = try #require(granted(await h.requestPort(origin: origin)))
        #expect(await h.open(port, origin: origin).errorName == nil)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }
        try await far.write(Data("hi".utf8))
        #expect(bytes(await h.read(origin: origin, waitMs: 1000).body) == Array("hi".utf8))

        async let held = h.read(origin: origin, offset: 2, waitMs: 2000)
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        switch path {
        case "revoke": try await h.service.revoke(PortID(raw: port))
        case "forget": #expect(await h.send("port.forget", origin: origin, ["port": port]).errorName == nil)
        case "exception": try await h.service.removeInsecureException(origin)
        case "session": await h.service.endSession()
        default: try h.grants.revoke(PortID(raw: port)) // no reconcile: the next request must notice by itself
        }
        let reply = await held
        if path != "storeOnly" {
            #expect(reply.errorName == "NetworkError", "held read must fail at once")
            #expect(ContinuousClock.now - started < .milliseconds(500))
        }
        let after = await h.read(origin: origin, offset: 2)
        #expect(after.errorName != nil)
        #expect(await h.open(port, origin: origin).errorName != nil)
        #expect(await h.ports(origin: origin).isEmpty)
        #expect(await h.service.connectedPorts.isEmpty)
        // The device itself was released (exclusive lock dropped).
        await reopenable(pty.first)
    }

    private func reopenable(_ path: String) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let port = try? await SerialPort.open(path: path, options: SerialOptions(baudRate: 9600)) {
                await port.close()
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("\(path) still held after revocation")
    }

    @Test func persistentGrantsSurviveSessionEnd() async {
        let device = usbDevice("/dev/cu.x", registryID: 1)
        let h = Harness(chooser: { ScriptedChooser.picking($0, lifetime: .persistent) }, devices: [device])
        let port = granted(await h.requestPort())
        await h.service.endSession()
        #expect(await h.ports().first?["port"] as? String == port)
    }
}

@Suite struct InsecureOrigins {
    @Test func needExplicitException() async throws {
        let insecure = "http://homeassistant.local:8123"
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [usbDevice("/dev/cu.x", registryID: 1)])
        for type in ["serial.getPorts", "echo"] {
            let body: [String: Any] = type == "echo" ? ["data": ""] : [:]
            #expect(await h.send(type, origin: insecure, body).errorName == "SecurityError")
        }
        #expect(await h.requestPort(origin: insecure).errorName == "SecurityError")
        try h.grants.addInsecureException(insecure)
        #expect(granted(await h.requestPort(origin: insecure)) != nil)
        // Only that exact origin: another port or host on the LAN stays blocked.
        #expect(await h.send("serial.getPorts", origin: "http://homeassistant.local:8124", [:]).errorName == "SecurityError")
        let config = await h.send("config", origin: nil, [:])
        #expect(config.body?["insecureOrigins"] as? [String] == [insecure])
    }

    @Test func exceptionsOnlyForPlainHTTP() {
        let store = GrantStore(file: nil)
        for bad in ["https://a.example", "http://localhost:8080", "http://127.0.0.1", "ftp://x", "http://a.example/path", "nonsense"] {
            #expect(throws: GrantStoreError.self, "\(bad)") { try store.addInsecureException(bad) }
        }
        #expect(Origin.insecureOrigin(fromUserInput: " HomeAssistant.local:8123/lovelace ") == "http://homeassistant.local:8123")
        #expect(Origin.insecureOrigin(fromUserInput: "http://ha.lan:80") == "http://ha.lan")
        #expect(Origin.insecureOrigin(fromUserInput: "https://ha.lan") == nil)
        #expect(Origin.insecureOrigin(fromUserInput: "localhost:8000") == nil)
        #expect(Origin.insecureOrigin(fromUserInput: "http://user:pw@ha.lan") == nil)
    }
}

@Suite struct RequestPortFlow {
    @Test func pendingRequestIsResendSafeAndOnePerOrigin() async {
        let gate = AsyncStream<Void>.makeStream()
        let device = usbDevice("/dev/cu.x", registryID: 1)
        let h = Harness(chooser: { _ in
            ScriptedChooser { _ in
                for await _ in gate.stream { break }
                return .selected(device, .session)
            }
        }, devices: [device])
        #expect(await h.requestPort(waitMs: 50).body?["status"] as? String == "pending")
        #expect(await h.requestPort(request: hexID("2"), waitMs: 0).errorName == "InvalidStateError")
        #expect(await h.requestPort(filters: [["usbVendorId": 1]], waitMs: 0).errorName == "InvalidStateError")
        // Another origin is not blocked by A's pending chooser (it queues natively).
        #expect(await h.requestPort(origin: originB, waitMs: 0).body?["status"] as? String == "pending")
        async let resent = h.requestPort(waitMs: 2000)
        try? await Task.sleep(for: .milliseconds(50))
        gate.continuation.yield()
        let first = granted(await resent)
        #expect(first != nil)
        // A late resend of the same request gets the same answer, not a second chooser.
        #expect(granted(await h.requestPort(waitMs: 0)) == first)
    }

    @Test func abandonedChooserIsClosed() async {
        let chooser = ScriptedChooser.waitingForever()
        var limits = Harness.limits()
        limits.chooserAbandonAfter = .milliseconds(150)
        let h = Harness(chooser: { _ in chooser }, limits: limits)
        #expect(await h.requestPort(waitMs: 0).body?["status"] as? String == "pending")
        try? await Task.sleep(for: .milliseconds(600))
        #expect(chooser.cancellations == 1)
        #expect(await h.requestPort(waitMs: 0).errorName == "NotFoundError")
    }
}

@Suite struct SerialPortsThroughTheBridge {
    @Test func dataSignalsAndClose() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        let opened = await h.open(port)
        #expect(opened.body?["credit"] as? Int == BridgeService.Limits().serialWriteWindow)
        // Resent open is idempotent.
        #expect(await h.open(port).errorName == nil)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }

        let payload = (0..<3000).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let w = await h.send("stream.write", ["stream": hexID("e"), "offset": 0, "data": b64(payload), "waitMs": 0])
        #expect(w.body?["offset"] as? Int == 3000)
        #expect(Array(try await far.readAll(3000)) == payload)
        // A duplicate resend does not reach the device twice.
        _ = await h.send("stream.write", ["stream": hexID("e"), "offset": 0, "data": b64(payload), "waitMs": 0])

        try await far.write(Data([1, 2, 3]))
        #expect(bytes(await h.read(waitMs: 1000).body) == [1, 2, 3])
        #expect(bytes(await h.read(waitMs: 1000).body) == [1, 2, 3], "re-read from the same offset after a lost reply")
        #expect(bytes(await h.read(offset: 3, waitMs: 50).body) == [])
        #expect(try await far.readAll(1, timeout: .milliseconds(200)).isEmpty, "duplicate write leaked to the device")

        // PTYs have no modem lines: the bridge reports the OS failure as NetworkError, as the spec says.
        #expect(await h.send("port.getSignals", ["port": port]).errorName == "NetworkError")
        #expect(await h.send("stream.close", ["stream": hexID("e")]).errorName == "InvalidStateError")
        #expect(await h.send("port.close", ["port": port]).errorName == nil)
        #expect(await h.send("port.close", ["port": port]).errorName == nil)
        #expect(await h.service.connectedPorts.isEmpty)
        #expect(await h.open(port, stream: hexID("f")).errorName == nil, "reopen after close")
        _ = await h.send("port.close", ["port": port])
    }

    @Test func unpluggedGrantedDeviceFailsToOpen() async {
        let h = Harness(chooser: { ScriptedChooser.picking($0) }, devices: [usbDevice("/dev/cu.x", registryID: 1)])
        let port = granted(await h.requestPort())!
        h.devices.set([])
        #expect(await h.open(port).errorName == "NetworkError")
    }
}

extension SerialPort {
    fileprivate func readAll(_ count: Int, timeout: Duration = .seconds(5)) async throws -> Data {
        let deadline = ContinuousClock.now + timeout
        var data = Data()
        while data.count < count, ContinuousClock.now < deadline {
            if case let .data(chunk) = try await read(maxBytes: count - data.count, timeout: deadline - ContinuousClock.now) {
                data.append(chunk)
            }
        }
        return data
    }
}

// MARK: Grant store

@Suite struct GrantStorage {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "webserial-grants-\(UUID().uuidString)/sub/permissions.json")
    }

    @Test func persistsOnlyPersistentGrantsOwnerOnly() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent()) }
        let store = GrantStore(file: file)
        let kept = try store.add(origin: originA, device: usbDevice("/dev/cu.a", registryID: 1, serial: "A"), lifetime: .persistent)
        try store.add(origin: originA, device: usbDevice("/dev/cu.b", registryID: 2, serial: "B"), lifetime: .session)
        try store.addInsecureException("http://ha.lan:8123")

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let dirAttributes = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
        #expect(dirAttributes[.posixPermissions] as? Int == 0o700)
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("/dev/cu.b"))

        let reloaded = GrantStore(file: file)
        #expect(reloaded.allGrants == [kept])
        #expect(reloaded.isAllowed(origin: "http://ha.lan:8123"))
        #expect(reloaded.loadProblem == nil)
    }

    @Test func reselectingADeviceKeepsItsHandle() throws {
        let store = GrantStore(file: nil)
        let device = usbDevice("/dev/cu.a", registryID: 1)
        let first = try store.add(origin: originA, device: device, lifetime: .session)
        let replugged = usbDevice("/dev/cu.a", registryID: 9)
        let second = try store.add(origin: originA, device: replugged, lifetime: .persistent)
        #expect(first.id == second.id)
        #expect(second.lifetime == .persistent)
        #expect(store.allGrants.count == 1)
        #expect(try store.revoke(first.id, origin: originB) == nil)
        #expect(store.allGrants.count == 1)
    }

    @Test func unreadableFileGrantsNothingAndIsKept() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent()) }
        try GrantStore.writeOwnerOnly(Data(#"{"version":1,"grants":[{"id":"zz"}],"insecureOrigins":[]}"#.utf8), to: file)
        let store = GrantStore(file: file)
        #expect(store.allGrants.isEmpty)
        #expect(store.loadProblem != nil)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(siblings.contains { $0.hasPrefix("permissions.json.invalid-") })
    }

    @Test func looseModeIsTightenedAndSymlinksRefused() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent()) }
        let store = GrantStore(file: file)
        try store.addInsecureException("http://ha.lan")
        chmod(file.path, 0o644)
        _ = GrantStore(file: file)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        let link = file.deletingLastPathComponent().appending(path: "link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let viaLink = GrantStore(file: link)
        #expect(viaLink.insecureExceptions.isEmpty)
        #expect(viaLink.loadProblem != nil)
    }

    @Test func failedSaveRollsBackAddsButKeepsRemovals() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "webserial-ro-\(UUID().uuidString)")
        defer {
            chmod(root.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appending(path: "permissions.json")
        let store = GrantStore(file: file)
        let grant = try store.add(origin: originA, device: usbDevice("/dev/cu.a", registryID: 1), lifetime: .persistent)
        chmod(root.path, 0o500)
        #expect(throws: (any Error).self) {
            try store.add(origin: originB, device: usbDevice("/dev/cu.a", registryID: 1), lifetime: .persistent)
        }
        #expect(store.grants(origin: originB).isEmpty)
        #expect(throws: (any Error).self) { try store.revoke(grant.id) }
        #expect(store.allGrants.isEmpty, "a revocation must hold even when it cannot be saved")
        #expect(store.saveProblem != nil)
    }
}

// MARK: Chooser core

@MainActor
private final class RecordingPresenter: ChooserPresenter {
    var presented: [ChooserSession] = []
    var dismissed: [UUID] = []
    func present(_ session: ChooserSession) { presented.append(session) }
    func dismiss(_ session: ChooserSession) { dismissed.append(session.id) }
}

@MainActor @Suite struct ChooserCore {
    let cp2102 = usbDevice("/dev/cu.usbserial-1", registryID: 1)
    let ftdi = usbDevice("/dev/cu.usbserial-2", registryID: 2, vendor: 0x0403, product: 0x6001)
    let bluetooth = SerialDevice(path: "/dev/cu.Bluetooth-Incoming-Port", registryID: 3, usb: nil)

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func showsAndAcceptsOnlyFilteredDevices() async {
        let devices = StaticDevices([cp2102, ftdi, bluetooth])
        let presenter = RecordingPresenter()
        let coordinator = ChooserCoordinator(devices: devices, presenter: presenter, inputGuard: .zero)
        async let outcome = coordinator.choose(ChooserRequest(origin: originA, filters: [PortFilter(vendorID: 0x10C4)]))
        await waitFor { !presenter.presented.isEmpty }
        let session = try! #require(presenter.presented.first)
        #expect(session.devices == [cp2102])
        #expect(session.selection == nil, "nothing is preselected")
        session.selection = ftdi.registryID
        #expect(!session.connect(), "a device outside the filters cannot be chosen")
        session.selection = cp2102.registryID
        session.remember = true
        #expect(session.connect())
        #expect(await outcome == .selected(cp2102, .persistent))
        #expect(presenter.dismissed == [session.id])
    }

    @Test func noFiltersShowEverythingIncludingNonUSB() async {
        let session = ChooserSession(request: ChooserRequest(origin: originA, filters: []))
        session.update([ftdi, bluetooth, cp2102])
        #expect(Set(session.devices.map(\.registryID)) == [1, 2, 3])
    }

    @Test func inputGuardBlocksImmediateConnect() async throws {
        let devices = StaticDevices([cp2102])
        let presenter = RecordingPresenter()
        let coordinator = ChooserCoordinator(devices: devices, presenter: presenter, inputGuard: .milliseconds(200))
        async let outcome = coordinator.choose(ChooserRequest(origin: originA, filters: []))
        await waitFor { !presenter.presented.isEmpty }
        let session = try #require(presenter.presented.first)
        session.selection = cp2102.registryID
        #expect(!session.connect())
        try await Task.sleep(for: .milliseconds(250))
        #expect(session.connect())
        #expect(await outcome == .selected(cp2102, .session))
    }

    @Test func hotplugUpdatesListAndDropsVanishedSelection() async {
        let devices = StaticDevices([cp2102])
        let presenter = RecordingPresenter()
        let coordinator = ChooserCoordinator(devices: devices, presenter: presenter, inputGuard: .zero)
        async let outcome = coordinator.choose(ChooserRequest(origin: originA, filters: []))
        await waitFor { !presenter.presented.isEmpty }
        let session = presenter.presented[0]
        session.selection = cp2102.registryID
        devices.set([ftdi])
        await waitFor { session.devices == [ftdi] }
        #expect(session.selection == nil)
        #expect(!session.connect())
        session.cancel()
        #expect(await outcome == .cancelled)
    }

    @Test func requestsQueueAndCancellationDismisses() async {
        let presenter = RecordingPresenter()
        let coordinator = ChooserCoordinator(devices: StaticDevices([cp2102]), presenter: presenter, inputGuard: .zero)
        let first = Task { await coordinator.choose(ChooserRequest(origin: originA, filters: [])) }
        await waitFor { presenter.presented.count == 1 }
        let second = Task { await coordinator.choose(ChooserRequest(origin: originB, filters: [])) }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(presenter.presented.count == 1, "one chooser at a time")
        first.cancel()
        #expect(await first.value == .cancelled)
        await waitFor { presenter.presented.count == 2 }
        #expect(presenter.presented.last?.request.origin == originB)
        coordinator.cancelAll(origin: originB)
        #expect(await second.value == .cancelled)
        #expect(presenter.dismissed.count == 2)
    }
}
