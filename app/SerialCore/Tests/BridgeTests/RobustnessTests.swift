import Darwin
import Foundation
import SerialCore
import TestSupport
import Testing
@testable import Bridge

// M5 robustness (ADR 0013): surprise unplug releases the device at once, a restarted app or a quit browser
// leaves pages a fatal NetworkError rather than a stream that never comes back, two clients contend for one
// device cleanly, and per-site quotas keep one site from starving another.

/// How many of this process's descriptors refer to `path` (resolved through symlinks).
func descriptors(on path: String) -> Int {
    guard let real = realpath(path, nil) else { return 0 }
    defer { free(real) }
    let target = String(cString: real)
    let pid = getpid()
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return 0 }
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
    let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
    var count = 0
    for fd in fds.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
        var info = vnode_fdinfowithpath()
        let n = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
        guard n > 0 else { continue }
        let p = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if p == target { count += 1 }
    }
    return count
}

/// Polls `condition` until it holds or `timeout` passes.
func eventually(_ timeout: Duration = .seconds(3), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

private func write(_ h: Harness, _ data: [UInt8], offset: Int, stream: String = hexID("e"), client: ClientID = .local) async -> Decoded {
    await h.send("stream.write", client: client, ["stream": stream, "offset": offset, "data": b64(data), "waitMs": 0])
}

@Suite struct SurpriseUnplug {
    @Test func unplugReleasesTheDeviceAtOnceAndServesWhatArrivedBefore() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let baseline = descriptors(on: pty.first)
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        #expect(descriptors(on: pty.first) == baseline + 1)
        _ = await h.send("serial.watch", ["known": [], "waitMs": 0])

        let far = try await peer(pty.second)
        try await far.write(Data([1, 2, 3]))
        // Mid-transfer: a held read is parked when the cable goes.
        async let held = h.read(waitMs: 2000)
        try await Task.sleep(for: .milliseconds(100))
        await far.close()
        pty.disconnect()
        h.devices.set([])

        // The descriptor (and the exclusive hold) goes without the page closing anything.
        #expect(await eventually { descriptors(on: pty.first) == baseline }, "device descriptor leaked after unplug")
        var received = bytes(await held.body)
        var offset = received.count
        while received.count < 3 {
            let reply = await h.read(offset: offset, waitMs: 200)
            if reply.errorName != nil { break }
            received += bytes(reply.body)
            offset = received.count
        }
        #expect(received == [1, 2, 3], "bytes received before the unplug are still delivered")
        let after = await h.read(offset: offset, waitMs: 200)
        #expect(after.errorName == "NetworkError")
        #expect(await write(h, [9], offset: 0).errorName == "NetworkError")
        #expect(await h.send("port.drain", ["port": port, "offset": 0, "waitMs": 0]).errorName == "NetworkError")
        #expect(await h.send("port.getSignals", ["port": port]).errorName == "NetworkError")
        // The page closes the dead port; that always succeeds.
        #expect(await h.send("port.close", ["port": port]).errorName == nil)
        #expect(await h.service.connectedPorts.isEmpty)
        let watched = await h.send("serial.watch", ["known": [], "waitMs": 0]).body?["ports"] as? [[String: Any]]
        #expect(watched?.first?["connected"] as? Bool == false)
    }

    @Test func hangupNoticedByAReadAloneAlsoReleasesTheDevice() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let baseline = descriptors(on: pty.first)
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        // No hotplug notification (an I/O error, or a driver that reports removal late): the hangup the
        // descriptor sees is enough.
        pty.disconnect()
        let reply = await h.read(waitMs: 2000)
        #expect(reply.errorName == "NetworkError" || bytes(reply.body).isEmpty)
        #expect(await h.read(waitMs: 500).errorName == "NetworkError")
        #expect(await eventually { descriptors(on: pty.first) == baseline })
        #expect(await h.send("port.close", ["port": port]).errorName == nil)
    }

    @Test func replugAfterTheLossCanBeOpenedAgain() async throws {
        guard PTYPair.isAvailable else { return }
        let first = try PTYPair()
        let device = usbDevice(first.first, registryID: 1)
        let h = Harness(user: .picks(.session), devices: [device])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        first.disconnect()
        h.devices.set([])
        #expect(await eventually { await h.read(waitMs: 0).errorName == "NetworkError" })
        // Same identity on a new node (replug): the page closes the lost port and opens it again.
        let second = try PTYPair()
        h.devices.set([usbDevice(second.first, registryID: 2)])
        #expect(await h.open(port, stream: hexID("f")).errorName == "InvalidStateError", "still open until closed")
        #expect(await h.send("port.close", ["port": port]).errorName == nil)
        #expect(await h.open(port, stream: hexID("f")).errorName == nil)
        _ = await h.send("port.close", ["port": port])
    }
}

@Suite struct AppRestart {
    @Test func aRestartedAppAnswersOldStreamsWithNetworkErrorAndKeepsRememberedGrants() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let directory = FileManager.default.temporaryDirectory.appending(path: "webserial-restart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "permissions.json")
        let device = usbDevice(pty.first, registryID: 1)

        var persistent: String
        var session: String
        do {
            let before = Harness(user: .picks(.persistent), devices: [device], grants: GrantStore(file: file))
            persistent = try #require(granted(await before.requestPort()))
            let other = Harness(user: .picks(.session), devices: [device], grants: before.grants)
            session = try #require(granted(await other.requestPort(origin: originB)))
            #expect(await before.open(persistent).errorName == nil)
            _ = await before.send("port.close", ["port": persistent])
        }
        // A new process: same grant file, nothing in memory.
        let after = Harness(user: .ignores, devices: [device], grants: GrantStore(file: file))
        #expect(await after.read().errorName == "NetworkError", "the old stream is gone, fatally")
        #expect(await write(after, [1], offset: 0).errorName == "NetworkError")
        #expect(await after.send("port.setSignals", ["port": persistent, "dataTerminalReady": true]).errorName == "NetworkError")
        #expect(await after.ports().map { $0["port"] as? String } == [persistent], "remembered grants survive")
        #expect(await after.ports(origin: originB).isEmpty, "session grants end with the app")
        #expect(await after.open(session, origin: originB).errorName == "NotFoundError")
        #expect(await after.open(persistent, stream: hexID("f")).errorName == nil, "the page can reopen")
        _ = await after.send("port.close", ["port": persistent])
    }
}

@Suite struct BrowserQuit {
    @Test func onlyTheQuittingBrowsersStreamsClose() async throws {
        guard PTYPair.isAvailable else { return }
        let ptyA = try PTYPair()
        let ptyB = try PTYPair()
        let safari = ClientID(pid: 101)
        let preview = ClientID(pid: 202)
        let h = Harness(user: .picks(.persistent), devices: [
            usbDevice(ptyA.first, registryID: 1, product: 0xEA60, serial: "A"),
            usbDevice(ptyB.first, registryID: 2, product: 0x1234, serial: "B"),
        ])
        let baselineA = descriptors(on: ptyA.first)
        let baselineB = descriptors(on: ptyB.first)
        let portA = try #require(granted(await h.requestPort(filters: [["usbVendorId": 0x10C4, "usbProductId": 0xEA60]])))
        let portB = try #require(granted(await h.requestPort(origin: originB, filters: [["usbVendorId": 0x10C4, "usbProductId": 0x1234]])))
        #expect(await h.open(portA, client: safari).errorName == nil)
        #expect(await h.send("loopback.open", client: safari, ["stream": hexID("c")]).errorName == nil)
        #expect(await h.open(portB, origin: originB, client: preview).errorName == nil)

        await h.service.closeStreams(ofClientsWhere: { $0 == safari })
        #expect(descriptors(on: ptyA.first) == baselineA, "the quitting browser's device is released before this returns")
        #expect(await h.read().errorName == "NetworkError")
        #expect(await h.send("stream.read", ["stream": hexID("c"), "offset": 0, "maxBytes": 1, "waitMs": 0]).errorName == "NetworkError")
        #expect(h.grants.grants(origin: originA).count == 1, "quitting closes ports; it does not revoke remembered grants")
        // The other browser's port is untouched.
        #expect(descriptors(on: ptyB.first) == baselineB + 1)
        #expect(await h.read(origin: originB).errorName == nil)
        #expect(await h.service.connectedPorts.map(\.raw) == [portB])
        _ = await h.send("port.close", origin: originB, ["port": portB])
    }
}

@Suite struct ExclusiveAccess {
    @Test func twoOriginsOneDeviceAreArbitratedCleanly() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let portA = try #require(granted(await h.requestPort()))
        let portB = try #require(granted(await h.requestPort(origin: originB)))
        let safari = ClientID(pid: 101)
        let preview = ClientID(pid: 202)

        #expect(await h.open(portA, client: safari).errorName == nil)
        // The other browser's page finds the device busy: EWOULDBLOCK/EBUSY, NetworkError as in Chrome.
        let busy = await h.open(portB, origin: originB, client: preview)
        #expect(busy.errorName == "NetworkError")
        #expect(busy.errorMessage?.contains("already open") == true)
        // Nothing half-open is left behind for B, and A is unaffected.
        #expect(await h.service.connectedPorts.map(\.raw) == [portA])
        #expect(await write(h, [1, 2], offset: 0, client: safari).errorName == nil)
        // The holder releases; the waiting page can open at once.
        #expect(await h.send("port.close", client: safari, ["port": portA]).errorName == nil)
        #expect(await h.open(portB, origin: originB, client: preview).errorName == nil)
        #expect(await h.open(portA, stream: hexID("f"), client: safari).errorName == "NetworkError")
        _ = await h.send("port.close", origin: originB, ["port": portB])
    }

    @Test func sameOriginInTwoBrowsersGetsInvalidStateUntilReleased() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.persistent), devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port, client: ClientID(pid: 1)).errorName == nil)
        // One grant per origin: the second browser's page names the same handle (the polyfill reports any
        // open failure as NetworkError, per spec).
        #expect(await h.open(port, stream: hexID("f"), client: ClientID(pid: 2)).errorName == "InvalidStateError")
        _ = await h.send("port.close", ["port": port])
        #expect(await h.open(port, stream: hexID("f"), client: ClientID(pid: 2)).errorName == nil)
        _ = await h.send("port.close", ["port": port])
    }

    @Test func racingOpensNeverDeadlockAndExactlyOneWins() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let portA = try #require(granted(await h.requestPort()))
        let portB = try #require(granted(await h.requestPort(origin: originB)))
        for round in 0..<20 {
            async let a = h.open(portA, stream: hexID("a"), client: ClientID(pid: 1))
            async let b = h.open(portB, stream: hexID("b"), origin: originB, client: ClientID(pid: 2))
            let (ra, rb) = await (a, b)
            let winners = [ra, rb].filter { $0.errorName == nil }.count
            #expect(winners == 1, "round \(round): \(String(describing: ra.errorName)) / \(String(describing: rb.errorName))")
            #expect([ra, rb].allSatisfy { $0.errorName == nil || $0.errorName == "NetworkError" })
            _ = await h.send("port.close", ["port": portA])
            _ = await h.send("port.close", origin: originB, ["port": portB])
        }
        #expect(await h.service.connectedPorts.isEmpty)
    }
}

@Suite struct TouchReset {
    /// The Arduino "1200-baud touch": open at 1200, close (dropping DTR), reopen at the working rate. What
    /// matters natively is that the rate is really set, the close really releases the device before the
    /// reply, and the round trip is quick (bootloaders listen for a few hundred ms to a few seconds).
    @Test func openAt1200CloseAndReopenIsPromptAndReallyChangesTheRate() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)])
        let port = try #require(granted(await h.requestPort()))
        try clearHangUpOnClose(pty.first)
        let baseline = descriptors(on: pty.first)
        let clock = ContinuousClock()
        for _ in 0..<5 {
            let t0 = clock.now
            #expect(await h.open(port, baudRate: 1200).errorName == nil)
            let opened = clock.now
            var atTouch = try kernelAttributes(pty.first)
            #expect(cfgetospeed(&atTouch) == 1200)
            #expect(atTouch.c_cflag & tcflag_t(HUPCL) != 0, "closing must drop DTR")
            #expect(await h.send("port.close", ["port": port]).errorName == nil)
            let closed = clock.now
            #expect(descriptors(on: pty.first) == baseline, "close replies only after the descriptor is gone")
            #expect(await h.open(port, stream: hexID("f"), baudRate: 115_200).errorName == nil)
            var working = try kernelAttributes(pty.first)
            #expect(cfgetospeed(&working) == 115_200)
            #expect(opened - t0 < .milliseconds(250))
            #expect(closed - opened < .milliseconds(250))
            #expect(clock.now - t0 < .milliseconds(500))
            _ = await h.send("port.close", ["port": port])
        }
    }
}

/// As a previous user of the device might have left it.
private func clearHangUpOnClose(_ path: String) throws {
    let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { throw FixtureError("open \(path)") }
    defer { close(fd) }
    var attributes = termios()
    guard tcgetattr(fd, &attributes) == 0 else { throw FixtureError("tcgetattr") }
    attributes.c_cflag &= ~tcflag_t(HUPCL)
    guard tcsetattr(fd, TCSANOW, &attributes) == 0 else { throw FixtureError("tcsetattr") }
}

private func kernelAttributes(_ path: String) throws -> termios {
    let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { throw FixtureError("open \(path)") }
    defer { close(fd) }
    var attributes = termios()
    guard tcgetattr(fd, &attributes) == 0 else { throw FixtureError("tcgetattr") }
    return attributes
}

@Suite struct SiteGrouping {
    static let list: PublicSuffixList = {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let rules = try! String(contentsOf: root.appending(path: "third_party/psl/public_suffix_rules.txt"), encoding: .ascii)
        return PublicSuffixList(rules: rules)
    }()

    static var vectors: [(String, String?)] {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try! String(contentsOf: root.appending(path: "third_party/psl/test_psl.txt"), encoding: .utf8)
        // checkPublicSuffix('a.b.example.com', 'example.com'); ASCII inputs only: origins arrive punycoded.
        let pattern = #/^checkPublicSuffix\((null|'[^']*'), (null|'[^']*')\);/#
        return text.split(separator: "\n").compactMap { line -> (String, String?)? in
            guard let m = try? pattern.firstMatch(in: line), m.1 != "null", line.allSatisfy(\.isASCII) else { return nil }
            let unquote = { (s: Substring) -> String? in s == "null" ? nil : String(s.dropFirst().dropLast()) }
            return (unquote(m.1)!, unquote(m.2))
        }
    }

    @Test func matchesThePublicSuffixListsOwnVectors() {
        let vectors = Self.vectors
        #expect(vectors.count > 50)
        for (host, expected) in vectors {
            #expect(Self.list.registrableDomain(host) == expected, "\(host)")
        }
    }

    @Test func originsGroupBySite() {
        let sites = SiteKeys(Self.list)
        #expect(sites.site(of: "https://a.evil.example.com") == "example.com")
        #expect(sites.site(of: "https://b.evil.example.com:8443") == "example.com")
        #expect(sites.site(of: "http://example.com") == "example.com")
        #expect(sites.site(of: "https://alice.github.io") == "alice.github.io")
        #expect(sites.site(of: "https://bob.github.io") == "bob.github.io")
        #expect(sites.site(of: "https://x.y.co.uk") == "y.co.uk")
        #expect(sites.site(of: "https://192.168.1.10:8123") == "192.168.1.10")
        #expect(sites.site(of: "http://[::1]:8080") == "[::1]")
        #expect(sites.site(of: "http://localhost:3000") == "localhost")
        #expect(SiteKeys.perHost.site(of: "https://a.example.com") == "a.example.com")
    }
}

@Suite struct PerSiteQuotas {
    static func limits() -> BridgeService.Limits {
        var l = Harness.limits()
        l.maxWaitMs = 5000
        l.maxLoopbackStreamsPerSite = 4
        l.maxLoopbackStreams = 8
        l.maxCallsInFlightPerSite = 8
        return l
    }

    static func loopback(_ h: Harness, _ origin: String, _ n: Int) async -> Decoded {
        await h.send("loopback.open", origin: origin, ["stream": String(format: "%032x", n)])
    }

    @Test func subdomainsShareTheirSitesLoopbackBudget() async {
        let h = Harness(limits: Self.limits(), sites: SiteKeys(SiteGrouping.list))
        for i in 0..<4 { #expect(await Self.loopback(h, "https://s\(i).noisy.example.com", i).errorName == nil) }
        #expect(await Self.loopback(h, "https://s9.noisy.example.com", 9).errorName == "InvalidStateError")
        #expect(await Self.loopback(h, "https://other.example.org", 1).errorName == nil, "another site is not affected")
    }

    @Test func loopbackStreamsCannotTakeASerialPortsSlot() async throws {
        guard PTYPair.isAvailable else { return }
        let pty = try PTYPair()
        let h = Harness(user: .picks(.session), devices: [usbDevice(pty.first, registryID: 1)], limits: Self.limits(),
                        sites: SiteKeys(SiteGrouping.list))
        // Grant-less pages fill every loopback slot the app has.
        var n = 0
        for site in ["a.test", "b.test", "c.test"] {
            for _ in 0..<4 {
                _ = await Self.loopback(h, "https://\(site)", n)
                n += 1
            }
        }
        #expect(await Self.loopback(h, "https://d.test", n).errorName == "InvalidStateError")
        // A granted port still opens.
        let port = try #require(granted(await h.requestPort()))
        #expect(await h.open(port).errorName == nil)
        _ = await h.send("port.close", ["port": port])
    }

    @Test func oneSitesHeldCallsCannotStarveAnother() async {
        let h = Harness(limits: Self.limits(), sites: SiteKeys(SiteGrouping.list))
        _ = await Self.loopback(h, "https://www.quiet.example.org", 0)
        // Eight held hotplug watches across a noisy site's subdomains fill its in-flight budget.
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    _ = await h.send("serial.watch", origin: "https://n\(i % 4).noisy.example.com", id: 10 + i, ["known": [], "waitMs": 2000])
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
            let refused = await h.send("echo", origin: "https://n9.noisy.example.com", ["data": ""])
            #expect(refused.errorName == "InvalidStateError")
            #expect(refused.errorMessage?.contains("in flight") == true)
            // The quiet site is served at once, not queued behind the noisy one.
            let clock = ContinuousClock()
            let t0 = clock.now
            let w = await h.send("stream.write", origin: "https://www.quiet.example.org", [
                "stream": String(format: "%032x", 0), "offset": 0, "data": b64([7]), "waitMs": 0,
            ])
            #expect(w.errorName == nil)
            #expect(clock.now - t0 < .milliseconds(100))
        }
        // Once answered, the budget is back.
        #expect(await h.send("echo", origin: "https://n9.noisy.example.com", ["data": ""]).errorName == nil)
    }

    @Test func callsInFlightAreReleasedWhenAnswered() async {
        let h = Harness(limits: Self.limits(), sites: SiteKeys(SiteGrouping.list))
        for i in 0..<50 {
            #expect(await h.send("echo", origin: "https://x\(i % 3).noisy.example.com", ["data": ""]).errorName == nil)
        }
    }
}
