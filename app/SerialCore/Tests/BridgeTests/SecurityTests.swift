import Darwin
import Foundation
import SerialCore
import TestSupport
import Testing
@testable import Bridge

// Security invariants, tested adversarially against the service the XPC listener serves (ADR 0009, 0011):
// no device enumeration without a grant, no cross-origin leakage, revocation reaches live connections,
// insecure origins need an explicit exception, the popup chooser shows and accepts only filtered devices
// inside a live session, and page requests can never become extension UI requests.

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

/// How the test plays the user at the popup chooser. Every action goes through the same `ui.chooser.*` messages
/// the extension sends, so the native checks behind them are exercised.
private enum User {
    /// Picks the first device offered.
    case picks(GrantLifetime)
    /// Closes the chooser (Escape, click-away, popup closed).
    case dismisses
    /// Never opens the popup.
    case ignores
}

private struct OpenedChooser {
    let session: String
    let origin: String
    let devices: [[String: String]]
    var deviceIDs: [String] { devices.compactMap { $0["device"] } }
}

private struct Harness {
    let service: BridgeService
    let grants: GrantStore
    let devices: StaticDevices
    let user: User

    init(user: User = .ignores, devices: [SerialDevice] = [], limits: BridgeService.Limits = Harness.limits()) {
        grants = GrantStore(file: nil)
        self.devices = StaticDevices(devices)
        self.user = user
        service = BridgeService(limits: limits, environment: .init(grants: grants, devices: self.devices))
    }

    static func limits() -> BridgeService.Limits {
        var l = BridgeService.Limits()
        l.maxWaitMs = 2000
        l.chooserInputGuard = .zero
        return l
    }

    func send(_ type: String, origin: String? = originA, id: Int = 1, _ body: [String: Any]) async -> Decoded {
        await call(service, request(type, id: id, origin: origin, body))
    }

    /// A popup request: never carries an envelope origin.
    func ui(_ type: String, _ body: [String: Any] = [:]) async -> Decoded {
        await send(type, origin: nil, body)
    }

    /// Sends requestPort and lets `user` answer the chooser it opens.
    func requestPort(origin: String = originA, request id: String = hexID("1"), filters: [[String: Any]] = [], waitMs: Int = 1000) async -> Decoded {
        let message = request("serial.requestPort", origin: origin, ["request": id, "filters": filters, "waitMs": waitMs])
        async let reply = call(service, message)
        switch user {
        case .ignores:
            break
        case .dismisses:
            if let chooser = await openChooser(origin) { _ = await ui("ui.chooser.cancel", ["session": chooser.session]) }
        case let .picks(lifetime):
            if let chooser = await openChooser(origin), let device = chooser.deviceIDs.first {
                _ = await select(chooser, device, remember: lifetime == .persistent)
            }
        }
        return await reply
    }

    /// Opens the popup chooser for `origin`, waiting briefly for its request to arrive.
    func openChooser(_ origin: String = originA) async -> OpenedChooser? {
        for _ in 0..<50 {
            if let body = (await ui("ui.chooser.open", ["origin": origin])).body {
                return OpenedChooser(
                    session: body["session"] as! String, origin: body["origin"] as! String,
                    devices: body["devices"] as! [[String: String]])
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    func select(_ chooser: OpenedChooser, _ device: String, remember: Bool = false) async -> Decoded {
        await ui("ui.chooser.select", ["session": chooser.session, "device": device, "remember": remember])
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
        let h = Harness(user: .dismisses, devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.ports().isEmpty)
        // A dismissed chooser grants nothing.
        #expect(await h.requestPort().errorName == "NotFoundError")
        #expect(await h.ports().isEmpty)
        #expect(h.grants.allGrants.isEmpty)
    }

    @Test func guessedPortHandlesAreRejected() async {
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.open(hexID("0")).errorName == "NotFoundError")
        #expect(await h.send("port.getSignals", ["port": hexID("0")]).errorName == "InvalidStateError")
        #expect(await h.send("port.forget", ["port": hexID("0")]).errorName == nil)
    }

    @Test func grantRevealsOnlyHandleAndUSBIDs() async {
        let device = usbDevice("/dev/cu.usbserial-SECRET", registryID: 7, serial: "SERIAL-SECRET")
        let h = Harness(devices: [device])
        async let rawReply = h.service.handle(request(
            "serial.requestPort", origin: originA, ["request": hexID("1"), "filters": [], "waitMs": 1000]))
        let chooser = try! #require(await h.openChooser())
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == nil)
        let raw = String(decoding: await rawReply, as: UTF8.self)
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
        let h = Harness(user: .picks(.session), devices: [device])
        #expect(granted(await h.requestPort()) != nil)
        h.devices.set([])
        #expect(await h.ports().isEmpty)
        // Replugged (new registry entry, same identity): available again under the same handle.
        h.devices.set([usbDevice("/dev/cu.x", registryID: 2)])
        #expect(await h.ports().count == 1)
    }

    @Test(arguments: [
        #"[{}]"#, #"[{"usbProductId": 1}]"#, #"[{"usbVendorId": 70000}]"#, #"[{"usbVendorId": 1, "bluetoothServiceClassId": "x"}]"#,
        #"{"usbVendorId": 1}"#,
    ])
    func malformedFiltersAreSchemaErrors(filters: String) async {
        let h = Harness()
        let parsed = try! JSONSerialization.jsonObject(with: Data(filters.utf8), options: .fragmentsAllowed)
        let reply = await h.send("serial.requestPort", ["request": hexID("1"), "filters": parsed, "waitMs": 0])
        #expect(reply.errorName == "DataError")
    }
}

/// The popup's requests (ADR 0011): only the extension's own UI may send them, so they never carry a page
/// origin, and none of them works outside what the user is shown.
@Suite struct ExtensionUIBoundary {
    @Test(arguments: [
        ("ui.state", #"{}"#), ("ui.revoke", #"{"port": "00000000000000000000000000000000"}"#),
        ("ui.exception.add", #"{"origin": "http://ha.lan"}"#), ("ui.exception.remove", #"{"origin": "http://ha.lan"}"#),
        ("ui.chooser.open", #"{"origin": "https://a.example"}"#), ("ui.chooser.poll", #"{"session": "00000000000000000000000000000000"}"#),
        ("ui.chooser.cancel", #"{"session": "00000000000000000000000000000000"}"#),
        ("ui.chooser.select", #"{"session": "00000000000000000000000000000000", "device": "00000000000000000000000000000000", "remember": false}"#),
    ])
    func pageOriginatedUIRequestsAreRejected(type: String, json: String) async {
        let body = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        // A ui.* request carrying a page origin is a schema violation: nothing a page sends can become one.
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.send(type, origin: originA, body).errorName == "DataError")
        #expect(await h.ui(type, body.merging(["extra": 1]) { a, _ in a }).errorName == "DataError")
    }

    @Test func pageRequestsNeedTheirOrigin() async {
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        for type in ["serial.getPorts", "serial.requestPort"] {
            let body: [String: Any] = type == "serial.getPorts" ? [:] : ["request": hexID("1"), "filters": [], "waitMs": 0]
            #expect(await h.ui(type, body).errorName == "DataError")
        }
    }

    @Test func noDeviceListWithoutAPendingRequest() async {
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.ui("ui.chooser.open", ["origin": originA]).errorName == "NotFoundError")
        let state = await h.ui("ui.state")
        #expect(state.body?["pending"] as? [String] == [])
        #expect(state.body?["grants"] as? [Any] != nil)
        #expect(!String(describing: state.body ?? [:]).contains("/dev/"), "management state lists no devices")
    }

    @Test func chooserIsScopedToTheRequestingOriginAndItsFilters() async {
        let cp2102 = usbDevice("/dev/cu.usbserial-1", registryID: 1)
        let ftdi = usbDevice("/dev/cu.usbserial-2", registryID: 2, vendor: 0x0403, product: 0x6001)
        let h = Harness(devices: [cp2102, ftdi])
        async let pending = h.requestPort(origin: originB, filters: [["usbVendorId": 0x0403, "usbProductId": 0x6001]], waitMs: 300)
        let chooser = try! #require(await h.openChooser(originB))
        #expect(chooser.origin == originB)
        #expect(chooser.devices.count == 1)
        #expect(chooser.devices.first?["detail"]?.contains("0403:6001") == true)
        #expect(chooser.devices.first?["device"]?.count == 32, "rows carry opaque ids, not paths or registry IDs")
        // Another origin has no pending request, so no chooser and no device list.
        #expect(await h.ui("ui.chooser.open", ["origin": originA]).errorName == "NotFoundError")
        #expect((await h.ui("ui.state")).body?["pending"] as? [String] == [originB])
        _ = await pending
    }

    @Test func selectionOutsideTheOfferedListIsRefused() async {
        let cp2102 = usbDevice("/dev/cu.usbserial-1", registryID: 1)
        let ftdi = usbDevice("/dev/cu.usbserial-2", registryID: 2, vendor: 0x0403, product: 0x6001)
        let h = Harness(devices: [cp2102])
        async let reply = h.requestPort(filters: [["usbVendorId": 0x10C4]], waitMs: 2000)
        let chooser = try! #require(await h.openChooser())
        // An id never offered, and a device plugged in after the list was shown, are both refused.
        #expect(await h.select(chooser, hexID("9")).errorName == "NotFoundError")
        h.devices.set([cp2102, ftdi])
        #expect(chooser.devices.count == 1)
        // The filtered-out device is never offered, even after a refresh.
        let polled = await h.ui("ui.chooser.poll", ["session": chooser.session])
        #expect((polled.body?["devices"] as? [[String: String]])?.count == 1)
        // A device that was offered but has since been unplugged is refused too.
        h.devices.set([ftdi])
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == "NotFoundError")
        #expect(h.grants.allGrants.isEmpty)
        h.devices.set([cp2102])
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == nil, "the stable id selects once it is back")
        #expect(granted(await reply) != nil)
    }

    @Test func sessionTokensAreNotTransferable() async {
        let device = usbDevice("/dev/cu.x", registryID: 1)
        let h = Harness(devices: [device])
        async let a = h.requestPort(origin: originA, waitMs: 2000)
        async let b = h.requestPort(origin: originB, waitMs: 2000)
        let chooserA = try! #require(await h.openChooser(originA))
        let chooserB = try! #require(await h.openChooser(originB))
        // B's device id under A's session (and a made-up session) grants nothing.
        #expect(await h.select(chooserA, chooserB.deviceIDs[0]).errorName == "NotFoundError")
        let forged = OpenedChooser(session: hexID("7"), origin: originA, devices: chooserA.devices)
        #expect(await h.select(forged, chooserA.deviceIDs[0]).errorName == "InvalidStateError")
        #expect(h.grants.allGrants.isEmpty)
        // Opening A again (a second popup) replaces its view: the first token stops working.
        let reopened = try! #require(await h.openChooser(originA))
        #expect(await h.select(chooserA, chooserA.deviceIDs[0]).errorName == "InvalidStateError")
        #expect(await h.select(reopened, reopened.deviceIDs[0]).errorName == nil)
        _ = await h.ui("ui.chooser.cancel", ["session": chooserB.session])
        #expect(granted(await a) != nil)
        #expect(await b.errorName == "NotFoundError")
        #expect(h.grants.allGrants.map(\.origin) == [originA])
    }

    @Test func viewExpiresWithoutPollsButTheRequestStaysPending() async throws {
        var limits = Harness.limits()
        limits.chooserViewTTL = .milliseconds(150)
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)], limits: limits)
        async let reply = h.requestPort(waitMs: 2000)
        let chooser = try #require(await h.openChooser())
        try await Task.sleep(for: .milliseconds(100))
        #expect(await h.ui("ui.chooser.poll", ["session": chooser.session]).errorName == nil, "a poll keeps it alive")
        try await Task.sleep(for: .milliseconds(100))
        #expect(await h.ui("ui.chooser.poll", ["session": chooser.session]).errorName == nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await h.ui("ui.chooser.poll", ["session": chooser.session]).errorName == "InvalidStateError")
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == "InvalidStateError")
        #expect(h.grants.allGrants.isEmpty)
        // The page is still waiting; clicking the toolbar button again opens a fresh view.
        let again = try #require(await h.openChooser())
        #expect(await h.select(again, again.deviceIDs[0]).errorName == nil)
        #expect(granted(await reply) != nil)
    }

    @Test func inputGuardIsEnforcedNatively() async throws {
        var limits = Harness.limits()
        limits.chooserInputGuard = .milliseconds(200)
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)], limits: limits)
        async let reply = h.requestPort(waitMs: 2000)
        let chooser = try #require(await h.openChooser())
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == "InvalidStateError")
        try await Task.sleep(for: .milliseconds(250))
        #expect(await h.select(chooser, chooser.deviceIDs[0], remember: true).errorName == nil)
        #expect(granted(await reply) != nil)
        #expect(h.grants.allGrants.first?.lifetime == .persistent)
    }

    @Test func cancelIsIdempotentAndEndsTheRequest() async {
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        async let reply = h.requestPort(waitMs: 2000)
        let chooser = await h.openChooser()!
        #expect(await h.ui("ui.chooser.cancel", ["session": chooser.session]).errorName == nil)
        #expect(await h.ui("ui.chooser.cancel", ["session": chooser.session]).errorName == nil)
        #expect(await reply.errorName == "NotFoundError")
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == "InvalidStateError")
    }
}

@Suite struct NoCrossOriginLeakage {
    @Test func grantsAndHandlesAreScopedToTheirOrigin() async {
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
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
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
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
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        if path == "exception" { #expect(await h.ui("ui.exception.add", ["origin": origin]).errorName == nil) }
        let port = try #require(granted(await h.requestPort(origin: origin)))
        #expect(await h.open(port, origin: origin).errorName == nil)
        #expect(((await h.ui("ui.state")).body?["grants"] as? [[String: Any]])?.first?["inUse"] as? Bool == true)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }
        try await far.write(Data("hi".utf8))
        #expect(bytes(await h.read(origin: origin, waitMs: 1000).body) == Array("hi".utf8))

        async let held = h.read(origin: origin, offset: 2, waitMs: 2000)
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        switch path {
        case "revoke": #expect(await h.ui("ui.revoke", ["port": port]).errorName == nil)
        case "forget": #expect(await h.send("port.forget", origin: origin, ["port": port]).errorName == nil)
        case "exception": #expect(await h.ui("ui.exception.remove", ["origin": origin]).errorName == nil)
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
        let h = Harness(user: .picks(.persistent), devices: [device])
        let port = granted(await h.requestPort())
        await h.service.endSession()
        #expect(await h.ports().first?["port"] as? String == port)
        let listed = (await h.ui("ui.state")).body?["grants"] as? [[String: Any]]
        #expect(listed?.first?["remembered"] as? Bool == true)
        #expect(listed?.first?["usbVendorId"] as? Int == 0x10C4)
    }
}

@Suite struct InsecureOrigins {
    @Test func needExplicitException() async throws {
        let insecure = "http://homeassistant.local:8123"
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
        for type in ["serial.getPorts", "echo"] {
            let body: [String: Any] = type == "echo" ? ["data": ""] : [:]
            #expect(await h.send(type, origin: insecure, body).errorName == "SecurityError")
        }
        #expect(await h.requestPort(origin: insecure).errorName == "SecurityError")
        #expect(await h.ui("ui.exception.add", ["origin": insecure]).errorName == nil)
        #expect(granted(await h.requestPort(origin: insecure)) != nil)
        // Only that exact origin: another port or host on the LAN stays blocked.
        #expect(await h.send("serial.getPorts", origin: "http://homeassistant.local:8124", [:]).errorName == "SecurityError")
        let config = await h.send("config", origin: nil, [:])
        #expect(config.body?["insecureOrigins"] as? [String] == [insecure])
        #expect((await h.ui("ui.state")).body?["insecureOrigins"] as? [String] == [insecure])
    }

    @Test func removingAnExceptionClosesItsPendingChooser() async {
        let insecure = "http://ha.lan"
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        _ = await h.ui("ui.exception.add", ["origin": insecure])
        async let reply = h.requestPort(origin: insecure, waitMs: 2000)
        let chooser = try! #require(await h.openChooser(insecure))
        _ = await h.ui("ui.exception.remove", ["origin": insecure])
        #expect(await reply.errorName == "SecurityError")
        #expect(await h.select(chooser, chooser.deviceIDs[0]).errorName == "InvalidStateError")
    }

    @Test func exceptionsOnlyForPlainHTTP() async {
        let h = Harness()
        for bad in ["https://a.example", "http://localhost:8080", "http://127.0.0.1", "ftp://x", "http://a.example/path", "nonsense"] {
            #expect(await h.ui("ui.exception.add", ["origin": bad]).errorName == "DataError", "\(bad)")
        }
        #expect(h.grants.insecureExceptions.isEmpty)
        let store = GrantStore(file: nil)
        for bad in ["https://a.example", "http://localhost:8080", "http://127.0.0.1", "ftp://x", "http://a.example/path", "nonsense"] {
            #expect(throws: GrantStoreError.self, "\(bad)") { try store.addInsecureException(bad) }
        }
    }
}

@Suite struct RequestPortFlow {
    @Test func pendingRequestIsResendSafeAndOnePerOrigin() async {
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)])
        #expect(await h.requestPort(waitMs: 50).body?["status"] as? String == "pending")
        #expect(await h.requestPort(request: hexID("2"), waitMs: 0).errorName == "InvalidStateError")
        #expect(await h.requestPort(filters: [["usbVendorId": 1]], waitMs: 0).errorName == "InvalidStateError")
        // Another origin is not blocked by A's pending chooser.
        #expect(await h.requestPort(origin: originB, waitMs: 0).body?["status"] as? String == "pending")
        async let resent = h.requestPort(waitMs: 2000)
        let chooser = await h.openChooser()!
        _ = await h.select(chooser, chooser.deviceIDs[0])
        let first = granted(await resent)
        #expect(first != nil)
        // A late resend of the same request gets the same answer, not a second chooser.
        #expect(granted(await h.requestPort(waitMs: 0)) == first)
    }

    @Test func abandonedChooserIsClosed() async {
        var limits = Harness.limits()
        limits.chooserAbandonAfter = .milliseconds(150)
        let h = Harness(devices: [usbDevice("/dev/cu.x", registryID: 1)], limits: limits)
        #expect(await h.requestPort(waitMs: 0).body?["status"] as? String == "pending")
        let chooser = await h.openChooser()!
        try? await Task.sleep(for: .milliseconds(600))
        #expect(await h.requestPort(waitMs: 0).errorName == "NotFoundError")
        #expect(await h.ui("ui.chooser.poll", ["session": chooser.session]).errorName == "InvalidStateError")
        #expect((await h.ui("ui.state")).body?["pending"] as? [String] == [])
    }
}

@Suite struct SerialPortsThroughTheBridge {
    @Test func dataSignalsAndClose() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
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
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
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


// MARK: Protocol v4: receive errors, flushes, drain, hotplug watch

@Suite struct ReceiveErrorMarks {
    @Test func errorsStayUntilAcknowledgedAndKeepTheirOrder() {
        var marks = ReceiveMarks()
        marks.add(BridgeError(.parityError, "p"), at: 4)
        marks.add(BridgeError(.breakError, "b"), at: 4)
        marks.add(BridgeError(.framingError, "f"), at: 9)
        #expect(marks.next(after: 0)?.index == 1)
        // Re-reading without acknowledging (a lost reply) sees the same error again.
        #expect(marks.next(after: 0)?.error.name == .parityError)
        #expect(marks.next(after: 1)?.error.name == .breakError)
        marks.acknowledge(through: 2)
        #expect(marks.marks.map(\.index) == [3])
        #expect(marks.next(after: 2)?.offset == 9)
        #expect(marks.discardAll() == 3)
        #expect(marks.next(after: 0) == nil)
    }
}

@Suite struct PortStreamControl {
    @Test func flushInputDropsUnreadBytesAndMovesTheReader() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }

        try await far.write(Data([1, 2, 3, 4]))
        #expect(bytes(await h.read(waitMs: 1000).body).count > 0)
        let flushed = await h.send("port.flushInput", ["port": port])
        let offset = try #require(flushed.body?["offset"] as? Int)
        #expect(flushed.body?["errorsSeen"] as? Int == 0)
        #expect(bytes(await h.read(offset: 0, waitMs: 50).body) == [], "a stale read from before the flush gets nothing")
        try await far.write(Data([9]))
        #expect(bytes(await h.read(offset: offset, waitMs: 1000).body) == [9])
        _ = await h.send("port.close", ["port": port])
    }

    @Test func writeWithReadCarriesTheResponse() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }

        // The device answers a command: one message writes it and comes back with the answer.
        let responder = Task {
            let command = try await far.readAll(2)
            try await far.write(Data(command.reversed()))
        }
        let reply = await h.send("stream.write", [
            "stream": hexID("e"), "offset": 0, "data": b64([1, 2]), "waitMs": 2000,
            "read": ["offset": 0, "maxBytes": 64],
        ])
        try await responder.value
        #expect(reply.body?["offset"] as? Int == 2)
        let read = try #require(reply.body?["read"] as? [String: Any])
        #expect(read["offset"] as? Int == 0)
        #expect(bytes(read) == [2, 1])
        #expect(reply.body?["readError"] == nil)

        // Nothing arrives: the write part still lands and the read part ends empty at the hold.
        let quiet = await h.send("stream.write", [
            "stream": hexID("e"), "offset": 2, "data": b64([3]), "waitMs": 50, "read": ["offset": 2, "maxBytes": 64],
        ])
        #expect(quiet.body?["offset"] as? Int == 3)
        #expect(bytes(try #require(quiet.body?["read"] as? [String: Any])) == [])
        #expect(Array(try await far.readAll(1)) == [3])
        _ = await h.send("port.close", ["port": port])
    }

    @Test func aReadGathersAReplyThatArrivesInPieces() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }

        let sender = Task {
            try await Task.sleep(for: .milliseconds(50))
            try await far.write(Data([1]))
            try await Task.sleep(for: .milliseconds(1))
            try await far.write(Data([2, 3]))
        }
        let first = await h.read(waitMs: 2000)
        try await sender.value
        #expect(bytes(first.body) == [1, 2, 3])
        _ = await h.send("port.close", ["port": port])
    }

    @Test func flushOutputMakesHeldAndResentWritesDuplicates() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        let far = try await peer(pty.second)
        defer { Task { await far.close() } }

        // The page queued 10 bytes it never managed to send, then aborted: the cursor moves past them.
        let flushed = await h.send("port.flushOutput", ["port": port, "offset": 10])
        #expect(flushed.body?["offset"] as? Int == 10)
        let stale = await h.send("stream.write", ["stream": hexID("e"), "offset": 0, "data": b64([1, 2, 3]), "waitMs": 0])
        #expect(stale.body?["offset"] as? Int == 10)
        let fresh = await h.send("stream.write", ["stream": hexID("e"), "offset": 10, "data": b64([7, 8]), "waitMs": 0])
        #expect(fresh.body?["offset"] as? Int == 12)
        #expect(Array(try await far.readAll(2)) == [7, 8])
        #expect(try await far.readAll(1, timeout: .milliseconds(200)).isEmpty, "discarded bytes reached the device")

        let drained = await h.send("port.drain", ["port": port, "offset": 12, "waitMs": 2000])
        #expect(drained.body?["drained"] as? Bool == true)
        #expect(await h.send("port.drain", ["port": port, "offset": 13, "waitMs": 0]).errorName == "InvalidStateError")
        _ = await h.send("port.close", ["port": port])
    }

    @Test func drainNeedsAnOpenPort() async {
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
        let port = granted(await h.requestPort())!
        #expect(await h.send("port.drain", ["port": port, "offset": 0, "waitMs": 0]).errorName == "InvalidStateError")
        #expect(await h.send("port.flushInput", ["port": port]).errorName == "InvalidStateError")
        #expect(await h.send("port.flushOutput", ["port": port, "offset": 0]).errorName == "InvalidStateError")
    }
}

@Suite struct HotplugWatch {
    private func watch(_ h: Harness, known: [[String: Any]], waitMs: Int, origin: String = originA) async -> [[String: Any]]? {
        (await h.send("serial.watch", origin: origin, ["known": known, "waitMs": waitMs])).body?["ports"] as? [[String: Any]]
    }

    @Test func answersAtOnceWhenThePageIsBehind() async {
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
        let port = granted(await h.requestPort())!
        let ports = await watch(h, known: [], waitMs: 5000)
        #expect(ports?.count == 1)
        #expect(ports?.first?["port"] as? String == port)
        #expect(ports?.first?["epoch"] as? Int == 0)
    }

    @Test func heldUntilAGrantedDeviceGoesAndComesBack() async throws {
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
        let port = granted(await h.requestPort())!
        let known: [[String: Any]] = [["port": port, "epoch": 0, "connected": true]]
        // Nothing changed: held for the whole wait, then the unchanged list.
        let start = ContinuousClock.now
        #expect(await watch(h, known: known, waitMs: 200)?.count == 1)
        #expect(ContinuousClock.now - start >= .milliseconds(150))

        async let unplugged = watch(h, known: known, waitMs: 5000)
        try await Task.sleep(for: .milliseconds(50))
        h.devices.set([])
        let gone = await unplugged
        #expect(gone?.count == 1, "absent grants stay listed, so a later plug-in is a connect")
        #expect(gone?.first?["connected"] as? Bool == false)

        async let replugged = watch(h, known: [["port": port, "epoch": 0, "connected": false]], waitMs: 5000)
        try await Task.sleep(for: .milliseconds(50))
        h.devices.set([usbDevice("/dev/cu.x", registryID: 2)])
        let back = await replugged
        #expect(back?.first?["port"] as? String == port)
        #expect(back?.first?["epoch"] as? Int == 1, "a replug is a new epoch")
        #expect(back?.first?["connected"] as? Bool == true)
    }

    @Test func otherDevicesAndOriginsDoNotWakeIt() async throws {
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.x", registryID: 1)])
        let port = granted(await h.requestPort())!
        let known: [[String: Any]] = [["port": port, "epoch": 0, "connected": true]]
        async let held = watch(h, known: known, waitMs: 300)
        try await Task.sleep(for: .milliseconds(50))
        // An unrelated device plugs in: the origin's own list is unchanged, so it learns nothing.
        h.devices.set([usbDevice("/dev/cu.x", registryID: 1), usbDevice("/dev/cu.y", registryID: 3, vendor: 0x1A86, serial: "Z")])
        let start = ContinuousClock.now
        #expect(await held?.count == 1)
        #expect(ContinuousClock.now - start >= .milliseconds(150), "an unrelated device ended the hold early")
        #expect(await watch(h, known: [], waitMs: 0, origin: originB)?.isEmpty == true)
    }

    @Test func rejectsDuplicateKnownPorts() async {
        let h = Harness()
        let entry: [String: Any] = ["port": hexID("1"), "epoch": 0, "connected": true]
        #expect(await h.send("serial.watch", ["known": [entry, entry], "waitMs": 0]).errorName == "DataError")
    }
}
