import Foundation
import os
import SerialCore

private let log = Logger(subsystem: "io.burns.webserial", category: "bridge")

/// The app's end of the bridge: takes one request (JSON bytes relayed by the appex) and produces one reply.
/// Treats every request as untrusted input. Everything is keyed on the browser-asserted origin in the
/// envelope: streams, pending choosers, grants and open ports (ADR 0009).
public actor BridgeService {
    public struct Limits: Sendable {
        /// The app's ceiling for one chunk; hello negotiates min(this, the extension's ceiling). A latency
        /// budget, not a Safari limit (ADR 0007).
        public var maxChunkBytes = 1024 * 1024
        /// Longest the app holds a read (or a write waiting for credit) before replying empty (ADR 0007).
        public var maxWaitMs = 20_000
        public var loopbackCapacity = 1024 * 1024
        /// Bytes accepted for a serial port and not yet handed to the kernel; the write credit.
        public var serialWriteWindow = 64 * 1024
        public var maxStreamsPerOrigin = 16
        public var maxStreams = 64
        /// Streams nobody has touched for this long are closed (pages that went away without closing).
        public var idleTimeout: Duration = .seconds(300)
        /// A chooser whose requestPort nobody has re-polled for this long is closed: the page went away.
        /// The polyfill re-polls at least every maxWaitMs.
        public var chooserAbandonAfter: Duration = .seconds(45)
        /// How long a finished requestPort keeps its answer for resends of the same request.
        public var chooserResultRetention: Duration = .seconds(60)
        /// A selection sooner than this after the popup opened a chooser is refused (ADR 0009, 0011).
        public var chooserInputGuard: Duration = .milliseconds(500)
        /// A chooser view the popup has not polled for this long ends: its token stops working and the device
        /// list is no longer served. The request itself stays pending (ADR 0011).
        public var chooserViewTTL: Duration = .seconds(10)

        public init() {}
    }

    /// Where grants and devices come from. The app passes the real ones.
    public struct Environment: Sendable {
        public var grants: GrantStore
        public var devices: any DeviceSource
        /// Problems found at startup, reported to the popup with `ui.state`.
        public var problems: [String]
        /// Called with the origin whenever a new requestPort starts waiting for the popup (dev hook only).
        public var chooserRequested: (@Sendable (String) -> Void)?

        public init(
            grants: GrantStore, devices: any DeviceSource, problems: [String] = [],
            chooserRequested: (@Sendable (String) -> Void)? = nil
        ) {
            self.grants = grants
            self.devices = devices
            self.problems = problems
            self.chooserRequested = chooserRequested
        }

        /// No devices, nothing persisted.
        public static func inert() -> Environment {
            Environment(grants: GrantStore(file: nil), devices: StaticDevices())
        }
    }

    /// Any number of parked requests, all woken together (serial.watch: one per page of an origin).
    private final class WaitGroup {
        var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

        func wake() {
            let all = waiters.values
            waiters.removeAll()
            for continuation in all { continuation.resume() }
        }

        func wake(_ token: UInt64) {
            waiters.removeValue(forKey: token)?.resume()
        }
    }

    private final class Slot {
        var token: UInt64 = 0
        var continuation: CheckedContinuation<Void, Never>?

        func wake() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// A serial port open for a page, behind one stream: writes go to the device, reads come from it.
    private final class SerialLink {
        let grant: PortID
        let port: SerialPort
        let token: UInt64
        /// Write cursor: offset of the next new byte (docs/protocol.md, "Streams").
        var txEnd = 0
        /// Accepted bytes not yet in the kernel.
        var txInFlight = 0
        var txFailure: BridgeError?
        var txTail: Task<Void, Never>?
        /// Bumped by flushOutput: queued writes of an older generation are dropped, not sent.
        var txGeneration = 0
        /// Every byte before this offset has been transmitted (tcdrain returned after it was queued).
        var drainedThrough = 0
        var draining: (through: Int, task: Task<Void, Never>)?
        var drainFailure: BridgeError?
        let drainers = Slot()
        var rxMarks = ReceiveMarks()

        init(grant: PortID, port: SerialPort, token: UInt64) {
            self.grant = grant
            self.port = port
            self.token = token
        }
    }

    private final class Stream {
        /// Loopback: the loop itself. Serial: received bytes, retained until the reader acknowledges them.
        var bytes: ByteStream
        var lastUsed: ContinuousClock.Instant
        var closed = false
        var closeReason = BridgeError(.invalidStateError, "stream closed")
        let readers = Slot()
        let writers = Slot()
        let serial: SerialLink?

        init(capacity: Int, now: ContinuousClock.Instant, serial: SerialLink? = nil) {
            bytes = ByteStream(capacity: capacity)
            lastUsed = now
            self.serial = serial
        }
    }

    private struct Key: Hashable {
        let origin: String
        let stream: StreamID
    }

    private struct ChoiceKey: Hashable {
        let origin: String
        let request: RequestID
    }

    private final class PendingChoice {
        let filters: [PortFilter]
        let session: ChooserSession
        var result: Result<[String: any Sendable], BridgeError>?
        var lastPolled: ContinuousClock.Instant
        var finishedAt: ContinuousClock.Instant?
        let waiters = Slot()

        init(session: ChooserSession, now: ContinuousClock.Instant) {
            filters = session.request.filters
            self.session = session
            lastPolled = now
        }
    }

    private struct Opening {
        let stream: StreamID
        let task: Task<Result<SerialPort, SerialError>, Never>
    }

    private static let revoked = BridgeError(.networkError, "permission for this port was revoked")

    private let limits: Limits
    private let env: Environment
    private let clock = ContinuousClock()
    private var streams: [Key: Stream] = [:]
    private var nextToken: UInt64 = 1
    /// Pending hold timers by waiter token; kept here so the timer task only carries a Sendable token.
    private var timers: [UInt64: Slot] = [:]
    private var choices: [ChoiceKey: PendingChoice] = [:]
    /// Open ports by grant; at most one connection per grant.
    private var connections: [PortID: Key] = [:]
    private var openings: [PortID: Opening] = [:]
    /// The device the user picked for a grant, by registry ID: tells apart devices that share an identity
    /// (a vendor serial number reused on every unit). Not persisted.
    private var chosenDevice: [PortID: UInt64] = [:]
    /// serial.watch requests parked until an origin's available ports change.
    private let watchers = WaitGroup()
    /// How many times each device identity has (re)appeared since the service started watching hotplug;
    /// tells a page that a port it saw went away and came back (docs/protocol.md, "Events").
    private var deviceEpochs: [DeviceIdentity: Int] = [:]
    private var presentDevices: Set<DeviceIdentity> = []
    private var deviceObserver: UUID?

    public init(limits: Limits = Limits(), environment: Environment = .inert()) {
        self.limits = limits
        env = environment
    }

    public func handle(_ json: Data) async -> Data {
        switch Envelope.parse(json) {
        case let .failure(failure):
            // id 0 is never valid, so the extension drops a reply it cannot route and its request times out.
            return Reply.error(id: failure.id ?? 0, BridgeError(.dataError, failure.violation.message)).encoded()
        case let .success(envelope):
            do {
                return Reply.result(id: envelope.id, body: try await perform(envelope.request)).encoded()
            } catch {
                return Reply.error(id: envelope.id, error).encoded()
            }
        }
    }

    // MARK: Management

    public var connectedPorts: Set<PortID> { Set(connections.keys) }

    /// Revokes one grant and closes its port before returning. A save failure is rethrown after the
    /// revocation took effect in memory.
    public func revoke(_ id: PortID) async throws {
        let outcome = Result { try env.grants.revoke(id) }
        await reconcile()
        _ = try outcome.get()
    }

    public func removeInsecureException(_ origin: String) async throws {
        let outcome = Result { try env.grants.removeInsecureException(origin) }
        await reconcile()
        try outcome.get()
    }

    /// Safari quit: session grants end.
    public func endSession() async {
        env.grants.clearSessionGrants()
        await reconcile()
    }

    /// Closes every port whose grant is gone or whose origin is no longer allowed, and cancels choosers for
    /// disallowed origins. Runs after every management change; requests also re-check on their own.
    public func reconcile() async {
        var closing: [SerialPort] = []
        for (id, key) in connections where env.grants.grant(id, origin: key.origin) == nil || !env.grants.isAllowed(origin: key.origin) {
            closing += teardown(key, reason: Self.revoked)
        }
        for (key, choice) in choices where choice.result == nil && !env.grants.isAllowed(origin: key.origin) {
            finishChoice(key, .cancelled)
        }
        for port in closing { await port.close() }
        watchers.wake()
    }

    // MARK: Dispatch

    private func perform(_ request: Request) async throws(BridgeError) -> [String: any Sendable] {
        sweep()
        if let reply = try await performUI(request) { return reply }
        if let origin = request.origin, !env.grants.isAllowed(origin: origin) {
            throw BridgeError(.securityError, "Web Serial requires a secure context")
        }
        switch request {
        case .uiState, .uiRevoke, .uiAddException, .uiRemoveException, .chooserOpen, .chooserPoll, .chooserSelect,
             .chooserCancel:
            preconditionFailure("handled by performUI")
        case let .hello(maxChunkBytes):
            return ["maxChunkBytes": min(maxChunkBytes, limits.maxChunkBytes), "maxWaitMs": limits.maxWaitMs]
        case .config:
            return ["insecureOrigins": env.grants.insecureExceptions.map(\.origin)]
        case let .echo(_, data):
            return ["data": data.base64EncodedString()]
        case let .loopbackOpen(origin, id):
            return ["credit": try openLoopback(Key(origin: origin, stream: id)).bytes.credit]
        case let .streamWrite(origin, id, offset, data, waitMs, read):
            let stream = try lookup(Key(origin: origin, stream: id))
            // With a read attached, the write part never holds; the read part does.
            let writeWait = read == nil ? waitMs : 0
            var reply = if let link = stream.serial {
                try await serialWrite(stream, link, offset: offset, data: data, waitMs: writeWait)
            } else {
                try await write(stream, offset: offset, data: data, waitMs: writeWait)
            }
            if let read {
                // The write part has happened: its result must reach the page even if the read part fails.
                do throws(BridgeError) {
                    reply["read"] = if let link = stream.serial {
                        try await serialRead(
                            stream, link, offset: read.offset, maxBytes: read.maxBytes, waitMs: waitMs,
                            errorsSeen: read.errorsSeen)
                    } else {
                        try await self.read(stream, offset: read.offset, maxBytes: read.maxBytes, waitMs: waitMs)
                    }
                } catch {
                    let readError: [String: any Sendable] = ["name": error.name.rawValue, "message": error.message]
                    reply["readError"] = readError
                }
            }
            return reply
        case let .streamRead(origin, id, offset, maxBytes, waitMs, errorsSeen):
            let stream = try lookup(Key(origin: origin, stream: id))
            if let link = stream.serial {
                return try await serialRead(
                    stream, link, offset: offset, maxBytes: maxBytes, waitMs: waitMs, errorsSeen: errorsSeen)
            }
            return try await read(stream, offset: offset, maxBytes: maxBytes, waitMs: waitMs)
        case let .streamClose(origin, id):
            let key = Key(origin: origin, stream: id)
            if streams[key]?.serial != nil { throw BridgeError(.invalidStateError, "a port's stream closes with port.close") }
            _ = teardown(key, reason: BridgeError(.invalidStateError, "stream closed"))
            return [:]
        case let .requestPort(origin, request, filters, waitMs):
            return try await requestPort(ChoiceKey(origin: origin, request: request), filters: filters, waitMs: waitMs)
        case let .getPorts(origin):
            return ["ports": availablePorts(origin: origin)]
        case let .watch(origin, known, waitMs):
            return ["ports": await watch(origin: origin, known: known, waitMs: waitMs)]
        case let .portFlushInput(origin, id):
            return try await flushInput(origin: origin, id)
        case let .portFlushOutput(origin, id, offset):
            return try await flushOutput(origin: origin, id, offset: offset)
        case let .portDrain(origin, id, offset, waitMs):
            return try await drain(origin: origin, id, offset: offset, waitMs: waitMs)
        case let .forget(origin, id):
            try await forget(origin: origin, id)
            return [:]
        case let .portOpen(origin, id, stream, options):
            return try await openPort(origin: origin, id, stream: stream, options: options)
        case let .portClose(origin, id):
            if let key = connections[id], key.origin == origin {
                for port in teardown(key, reason: BridgeError(.invalidStateError, "port closed")) { await port.close() }
            }
            return [:]
        case let .portSetSignals(origin, id, signals):
            let link = try openLink(origin: origin, id)
            do {
                try await link.port.setSignals(signals)
            } catch {
                throw Self.bridgeError(error)
            }
            return [:]
        case let .portGetSignals(origin, id):
            let link = try openLink(origin: origin, id)
            do {
                let s = try await link.port.signals()
                return [
                    "dataCarrierDetect": s.dataCarrierDetect, "clearToSend": s.clearToSend,
                    "ringIndicator": s.ringIndicator, "dataSetReady": s.dataSetReady,
                ]
            } catch {
                throw Self.bridgeError(error)
            }
        }
    }

    // MARK: Extension UI (ADR 0011)

    /// Requests from the toolbar popup. The background relays them only from the popup's own page; none of them
    /// carries a page origin. Returns nil for every other request.
    private func performUI(_ request: Request) async throws(BridgeError) -> [String: any Sendable]? {
        switch request {
        case .uiState:
            return uiState()
        case let .uiRevoke(id):
            do {
                try await revoke(id)
            } catch {
                // Revoked in memory already; the popup shows the save problem from ui.state.
                log.error("revocation could not be saved: \(String(describing: error), privacy: .public)")
            }
            return [:]
        case let .uiAddException(origin):
            guard origin.hasPrefix("http://"), !Origin.isPotentiallyTrustworthy(origin) else {
                throw BridgeError(.dataError, "only plain-HTTP origins need an exception")
            }
            do {
                try env.grants.addInsecureException(origin)
            } catch {
                throw BridgeError(.unknownError, "could not save the exception")
            }
            return [:]
        case let .uiRemoveException(origin):
            do {
                try await removeInsecureException(origin)
            } catch {
                log.error("exception removal could not be saved: \(String(describing: error), privacy: .public)")
            }
            return [:]
        case let .chooserOpen(origin):
            guard let choice = choices.first(where: { $0.key.origin == origin && $0.value.result == nil })?.value else {
                throw BridgeError(.notFoundError, "no port request is waiting for this site")
            }
            let view = choice.session.open(devices: env.devices.devices, now: clock.now)
            return [
                "session": view.token.raw, "origin": origin, "devices": Self.entries(view.entries),
                "guardMs": Self.milliseconds(limits.chooserInputGuard), "ttlMs": Self.milliseconds(limits.chooserViewTTL),
            ]
        case let .chooserPoll(token):
            let choice = try pendingChoice(token).choice
            return ["devices": Self.entries(try choice.session.refresh(token, devices: env.devices.devices, now: clock.now))]
        case let .chooserSelect(token, device, remember):
            let (key, choice) = try pendingChoice(token)
            let outcome = try choice.session.select(
                token, entry: device, remember: remember, devices: env.devices.devices, now: clock.now)
            finishChoice(key, outcome)
            _ = try choice.result?.get()
            return [:]
        case let .chooserCancel(token):
            // Idempotent: the popup also cancels on close, after a choice may already have finished it.
            if let pending = try? pendingChoice(token) { finishChoice(pending.key, .cancelled) }
            return [:]
        default:
            return nil
        }
    }

    private func pendingChoice(_ token: ChooserToken) throws(BridgeError) -> (key: ChoiceKey, choice: PendingChoice) {
        guard let entry = choices.first(where: { $0.value.result == nil && $0.value.session.owns(token) }) else {
            throw BridgeError(.invalidStateError, "the chooser session has ended")
        }
        return (key: entry.key, choice: entry.value)
    }

    private func uiState() -> [String: any Sendable] {
        let grants: [[String: any Sendable]] = env.grants.allGrants.map { grant in
            var entry: [String: any Sendable] = [
                "port": grant.id.raw, "origin": grant.origin, "name": String(grant.deviceName.prefix(200)),
                "remembered": grant.lifetime == .persistent, "inUse": connections[grant.id] != nil,
            ]
            if let ids = grant.usbIDs {
                entry["usbVendorId"] = Int(ids.vendorID)
                entry["usbProductId"] = Int(ids.productID)
            }
            return entry
        }
        let pending = Set(choices.filter { $0.value.result == nil }.map(\.key.origin)).sorted()
        return [
            "grants": grants, "insecureOrigins": env.grants.insecureExceptions.map(\.origin), "pending": pending,
            // The extension caps strings it accepts; problem texts quote OS errors of unbounded length.
            "problems": (env.problems + [env.grants.loadProblem, env.grants.saveProblem].compactMap { $0 }).map { String($0.prefix(500)) },
        ]
    }

    private static func entries(_ entries: [ChooserEntry]) -> [[String: any Sendable]] {
        entries.map { ["device": $0.id, "name": String($0.name.prefix(200)), "detail": String($0.detail.prefix(200))] }
    }

    private static func milliseconds(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: Ports and grants

    /// Ports `origin` was granted whose device is plugged in (spec getPorts()). Never lists anything else.
    private func availablePorts(origin: String) -> [[String: any Sendable]] {
        let present = Set(env.devices.devices.map(\.id))
        return env.grants.grants(origin: origin).filter { present.contains($0.device) }.map(Self.portEntry)
    }

    private static func portEntry(_ grant: Grant) -> [String: any Sendable] {
        var info: [String: any Sendable] = [:]
        if let ids = grant.usbIDs {
            info["usbVendorId"] = Int(ids.vendorID)
            info["usbProductId"] = Int(ids.productID)
        }
        return ["port": grant.id.raw, "info": info]
    }

    private func requestPort(_ key: ChoiceKey, filters: [PortFilter], waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        if choices[key] == nil {
            // One chooser per origin at a time; a page cannot stack prompts.
            if choices.contains(where: { $0.key.origin == key.origin && $0.value.result == nil }) {
                throw BridgeError(.invalidStateError, "another port request from this origin is pending")
            }
            let session = ChooserSession(
                request: ChooserRequest(origin: key.origin, filters: filters), inputGuard: limits.chooserInputGuard,
                ttl: limits.chooserViewTTL)
            choices[key] = PendingChoice(session: session, now: clock.now)
            env.chooserRequested?(key.origin)
            Task { [weak self, abandon = limits.chooserAbandonAfter] in
                while let self, await self.watchChoice(key) {
                    try? await Task.sleep(for: abandon / 3)
                }
            }
        }
        guard let choice = choices[key], choice.filters == filters else {
            throw BridgeError(.invalidStateError, "request id reused with different filters")
        }
        choice.lastPolled = clock.now
        if choice.result == nil { await wait(on: choice.waiters, ms: waitMs) }
        guard let result = choice.result else { return ["status": "pending"] }
        var body = try result.get()
        body["status"] = "granted"
        return body
    }

    /// Returns false once the choice is settled. Cancels a chooser nobody is polling for any more.
    private func watchChoice(_ key: ChoiceKey) -> Bool {
        guard let choice = choices[key], choice.result == nil else { return false }
        if clock.now - choice.lastPolled > limits.chooserAbandonAfter {
            log.notice("closing abandoned chooser")
            finishChoice(key, .cancelled)
        }
        return true
    }

    private func finishChoice(_ key: ChoiceKey, _ outcome: ChooserOutcome) {
        guard let choice = choices[key], choice.result == nil else { return }
        switch outcome {
        case .cancelled where !env.grants.isAllowed(origin: key.origin):
            choice.result = .failure(BridgeError(.securityError, "Web Serial requires a secure context"))
        case .cancelled:
            // Spec wording (and Chrome's) for a dismissed chooser.
            choice.result = .failure(BridgeError(.notFoundError, "No port selected by the user."))
        case let .selected(device, lifetime):
            if !env.grants.isAllowed(origin: key.origin) {
                choice.result = .failure(BridgeError(.securityError, "Web Serial requires a secure context"))
            } else if !device.matches(choice.filters) {
                choice.result = .failure(BridgeError(.notFoundError, "No port selected by the user."))
            } else {
                do {
                    let grant = try env.grants.add(origin: key.origin, device: device, lifetime: lifetime)
                    chosenDevice[grant.id] = device.registryID
                    choice.result = .success(Self.portEntry(grant))
                } catch {
                    choice.result = .failure(BridgeError(.unknownError, "could not save the permission"))
                }
            }
        }
        choice.finishedAt = clock.now
        choice.waiters.wake()
        watchers.wake()
    }

    private func forget(origin: String, _ id: PortID) async throws(BridgeError) {
        do {
            try env.grants.revoke(id, origin: origin)
        } catch {
            // The grant is gone in memory; only the saved copy may linger. Spec forget() cannot fail, and the
            // management UI shows the save problem.
            log.error("forget could not be saved: \(String(describing: error), privacy: .public)")
        }
        chosenDevice[id] = nil
        await reconcile()
    }

    /// The present device for a grant: the one the user picked if it is still there, else the first with
    /// the same identity.
    private func device(for grant: Grant) -> SerialDevice? {
        let present = env.devices.devices.filter { $0.id == grant.device }
        return present.first { $0.registryID == chosenDevice[grant.id] } ?? present.first
    }

    private func openPort(origin: String, _ id: PortID, stream: StreamID, options: SerialOptions) async throws(BridgeError) -> [String: any Sendable] {
        guard let grant = env.grants.grant(id, origin: origin) else { throw BridgeError(.notFoundError, "unknown port") }
        let key = Key(origin: origin, stream: stream)
        if let existing = connections[id] {
            // A resend of the open that succeeded is answered again; anything else is a second open.
            guard existing == key, let s = streams[key], let link = s.serial else {
                throw BridgeError(.invalidStateError, "port is already open")
            }
            return ["credit": limits.serialWriteWindow - link.txInFlight]
        }
        if let opening = openings[id] {
            guard opening.stream == stream else { throw BridgeError(.invalidStateError, "port is already open") }
            _ = await opening.task.value
            guard connections[id] == key else { throw BridgeError(.networkError, "failed to open the port") }
            return ["credit": limits.serialWriteWindow]
        }
        guard streams[key] == nil else { throw BridgeError(.invalidStateError, "stream id in use") }
        try checkStreamLimits(origin: origin)
        guard let device = device(for: grant) else { throw BridgeError(.networkError, "device is not connected") }
        let task = Task { () -> Result<SerialPort, SerialError> in
            do throws(SerialError) {
                return .success(try await SerialPort.open(path: device.path, options: options))
            } catch {
                return .failure(error)
            }
        }
        openings[id] = Opening(stream: stream, task: task)
        let result = await task.value
        openings[id] = nil
        let port: SerialPort
        switch result {
        case let .failure(error): throw Self.bridgeError(error)
        case let .success(opened): port = opened
        }
        // Permission may have been withdrawn while the device was opening.
        guard env.grants.grant(id, origin: origin) != nil, env.grants.isAllowed(origin: origin) else {
            await port.close()
            throw Self.revoked
        }
        let link = SerialLink(grant: id, port: port, token: nextToken)
        nextToken += 1
        streams[key] = Stream(capacity: limits.maxChunkBytes, now: clock.now, serial: link)
        connections[id] = key
        return ["credit": limits.serialWriteWindow]
    }

    /// The open link for a granted port, re-checking the grant on every use.
    private func openLink(origin: String, _ id: PortID) throws(BridgeError) -> SerialLink {
        guard let key = connections[id], key.origin == origin, let stream = streams[key], let link = stream.serial else {
            throw BridgeError(.invalidStateError, "port is not open")
        }
        try checkGrant(stream, link, key)
        stream.lastUsed = clock.now
        return link
    }

    private func checkGrant(_ stream: Stream, _ link: SerialLink, _ key: Key) throws(BridgeError) {
        guard env.grants.grant(link.grant, origin: key.origin) != nil else {
            for port in teardown(key, reason: Self.revoked) { Task { await port.close() } }
            throw Self.revoked
        }
    }

    // MARK: Streams

    private func checkStreamLimits(origin: String) throws(BridgeError) {
        guard streams.count + openings.count < limits.maxStreams,
              streams.keys.count(where: { $0.origin == origin }) < limits.maxStreamsPerOrigin
        else {
            throw BridgeError(.invalidStateError, "too many open streams")
        }
    }

    private func openLoopback(_ key: Key) throws(BridgeError) -> Stream {
        if let existing = streams[key] {
            guard existing.serial == nil else { throw BridgeError(.invalidStateError, "stream id in use") }
            existing.lastUsed = clock.now
            return existing
        }
        try checkStreamLimits(origin: key.origin)
        let stream = Stream(capacity: limits.loopbackCapacity, now: clock.now)
        streams[key] = stream
        return stream
    }

    private func lookup(_ key: Key) throws(BridgeError) -> Stream {
        guard let stream = streams[key] else { throw BridgeError(.invalidStateError, "stream is not open") }
        if let link = stream.serial { try checkGrant(stream, link, key) }
        stream.lastUsed = clock.now
        return stream
    }

    /// Ends a stream: wakes its held requests with `reason`, forgets its port. Returns the port to close
    /// (the caller awaits it when it can, so revocation completes before it reports back).
    private func teardown(_ key: Key, reason: BridgeError) -> [SerialPort] {
        guard let stream = streams.removeValue(forKey: key) else { return [] }
        stream.closed = true
        stream.closeReason = reason
        stream.readers.wake()
        stream.writers.wake()
        guard let link = stream.serial else { return [] }
        connections[link.grant] = nil
        return [link.port]
    }

    private func write(_ stream: Stream, offset: Int, data: Data, waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        guard data.count <= limits.maxChunkBytes else {
            throw BridgeError(.dataError, "write of \(data.count) bytes exceeds maxChunkBytes \(limits.maxChunkBytes)")
        }
        // An empty write is a request for credit; a fully duplicate write is answered at once.
        if stream.bytes.credit == 0, data.isEmpty || offset + data.count > stream.bytes.end {
            await wait(on: stream.writers, ms: waitMs)
            if stream.closed { throw stream.closeReason }
        }
        if try stream.bytes.write(offset: offset, data: data) > 0 { stream.readers.wake() }
        return ["offset": stream.bytes.end, "credit": stream.bytes.credit]
    }

    private func read(_ stream: Stream, offset: Int, maxBytes: Int, waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        guard try stream.bytes.acknowledge(through: offset) else {
            return ["offset": offset, "data": ""]
        }
        stream.writers.wake()
        if stream.bytes.available(from: offset) == 0 {
            await wait(on: stream.readers, ms: waitMs)
            if stream.closed { throw stream.closeReason }
        }
        let data = stream.bytes.read(from: offset, max: min(maxBytes, limits.maxChunkBytes))
        return ["offset": offset, "data": data.base64EncodedString()]
    }

    /// Accepts the bytes past the write cursor (up to the credit window) and queues them for the device in
    /// order. Replies before they reach the kernel; a later write reports a device failure.
    private func serialWrite(_ stream: Stream, _ link: SerialLink, offset: Int, data: Data, waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        guard data.count <= limits.maxChunkBytes else {
            throw BridgeError(.dataError, "write of \(data.count) bytes exceeds maxChunkBytes \(limits.maxChunkBytes)")
        }
        if let failure = link.txFailure { throw failure }
        guard offset <= link.txEnd else {
            throw BridgeError(.invalidStateError, "write at \(offset) skips past stream end \(link.txEnd)")
        }
        let hasFresh = offset + data.count > link.txEnd
        if limits.serialWriteWindow - link.txInFlight <= 0, data.isEmpty || hasFresh {
            await wait(on: stream.writers, ms: waitMs)
            if stream.closed { throw stream.closeReason }
            if let failure = link.txFailure { throw failure }
        }
        // Re-read the cursor: a flushOutput while this write was held may have moved it past these bytes.
        let fresh = data.dropFirst(max(0, min(data.count, link.txEnd - offset)))
        let accepted = offset + data.count > link.txEnd
            ? Data(fresh.prefix(max(0, limits.serialWriteWindow - link.txInFlight))) : Data()
        if !accepted.isEmpty {
            link.txEnd += accepted.count
            link.txInFlight += accepted.count
            let previous = link.txTail
            let port = link.port
            let token = link.token
            let generation = link.txGeneration
            link.txTail = Task { [weak self] in
                await previous?.value
                var failure: SerialError?
                if await self?.isCurrent(token: token, generation: generation) == true {
                    do throws(SerialError) {
                        try await port.write(accepted)
                    } catch {
                        failure = error
                    }
                }
                await self?.serialWritten(token: token, generation: generation, count: accepted.count, failure: failure)
            }
        }
        return ["offset": link.txEnd, "credit": limits.serialWriteWindow - link.txInFlight]
    }

    private func link(token: UInt64) -> (stream: Stream, link: SerialLink)? {
        guard let stream = streams.values.first(where: { $0.serial?.token == token }), let link = stream.serial else { return nil }
        return (stream, link)
    }

    private func isCurrent(token: UInt64, generation: Int) -> Bool {
        link(token: token)?.link.txGeneration == generation
    }

    private func serialWritten(token: UInt64, generation: Int, count: Int, failure: SerialError?) {
        guard let (stream, link) = link(token: token) else { return }
        link.txInFlight -= count
        // Writes cut short by flushOutput end with AbortError; that is the discard working, not a failure.
        if let failure, generation == link.txGeneration, link.txFailure == nil { link.txFailure = Self.bridgeError(failure) }
        stream.writers.wake()
    }

    /// Serves bytes the reader has not acknowledged; when there are none, pulls from the device, holding up
    /// to the wait time. A non-fatal receive error is kept at its position until the reader acknowledges it
    /// (`errorsSeen`), so a re-read after a lost reply sees it again; a fatal one is replied as an error.
    private func serialRead(
        _ stream: Stream, _ link: SerialLink, offset: Int, maxBytes: Int, waitMs: Int, errorsSeen: Int
    ) async throws(BridgeError) -> [String: any Sendable] {
        guard try stream.bytes.acknowledge(through: offset) else {
            return ["offset": offset, "data": ""]
        }
        link.rxMarks.acknowledge(through: errorsSeen)
        let limit = min(maxBytes, limits.maxChunkBytes)
        if stream.bytes.available(from: offset) == 0, link.rxMarks.next(after: errorsSeen) == nil {
            let ms = min(waitMs, limits.maxWaitMs)
            if try await pull(stream, link, max: limit, timeout: .milliseconds(ms)) {
                // USB adapters deliver a reply in pieces a few ms apart; gathering them saves the page a
                // message each, which matters under the bridge's message budget (ADR 0006).
                let lingerEnd = ContinuousClock.now + Self.readLinger
                while stream.bytes.available(from: offset) < limit, ContinuousClock.now < lingerEnd,
                      link.rxMarks.next(after: errorsSeen) == nil,
                      try await pull(stream, link, max: limit - stream.bytes.available(from: offset), timeout: Self.readQuietGap, lingering: true) {}
            }
        }
        var reply: [String: any Sendable] = ["offset": offset]
        if let mark = link.rxMarks.next(after: errorsSeen) {
            let data = stream.bytes.read(from: offset, max: min(limit, max(0, mark.offset - offset)))
            reply["data"] = data.base64EncodedString()
            if offset + data.count >= mark.offset {
                let receiveError: [String: any Sendable] = [
                    "name": mark.error.name.rawValue, "message": mark.error.message, "index": mark.index,
                ]
                reply["receiveError"] = receiveError
            }
        } else {
            reply["data"] = stream.bytes.read(from: offset, max: limit).base64EncodedString()
        }
        return reply
    }

    static let readQuietGap: Duration = .milliseconds(5)
    static let readLinger: Duration = .milliseconds(25)

    /// One device read into the stream's buffer; true when bytes arrived. A non-fatal receive error is
    /// recorded as a mark at its position. A fatal one is thrown, except while `lingering`: the bytes already
    /// gathered go out first, and the port reports the failure again on the next read.
    private func pull(
        _ stream: Stream, _ link: SerialLink, max: Int, timeout: Duration, lingering: Bool = false
    ) async throws(BridgeError) -> Bool {
        let count = min(max, stream.bytes.credit)
        guard count > 0 else { return false }
        let result: SerialPort.ReadResult
        do {
            result = try await link.port.read(maxBytes: count, timeout: timeout)
        } catch where error.isNonFatalReceiveError {
            if stream.closed { throw stream.closeReason }
            link.rxMarks.add(Self.bridgeError(error), at: stream.bytes.end)
            return false
        } catch {
            if stream.closed { throw stream.closeReason }
            if lingering { return false }
            throw Self.bridgeError(error)
        }
        if stream.closed { throw stream.closeReason }
        guard case let .data(bytes) = result else { return false }
        // Appended at the end: a concurrent, superseded read may have advanced it meanwhile.
        _ = try stream.bytes.write(offset: stream.bytes.end, data: bytes)
        return true
    }

    /// `readable.cancel()`: drops everything received and not yet read, receive errors included. The reply
    /// is where the reader continues; a stale read from before it gets an empty reply.
    private func flushInput(origin: String, _ id: PortID) async throws(BridgeError) -> [String: any Sendable] {
        let link = try openLink(origin: origin, id)
        guard let key = connections[id], let stream = streams[key] else { throw BridgeError(.invalidStateError, "port is not open") }
        do {
            try await link.port.discardInput()
        } catch {
            // A disconnected port has nothing left to discard in the OS; the app-side copy still goes.
            if !stream.closed, error.kind != .network { throw Self.bridgeError(error) }
        }
        if stream.closed { throw stream.closeReason }
        let end = stream.bytes.end
        _ = try stream.bytes.acknowledge(through: end)
        let errorsSeen = link.rxMarks.discardAll()
        return ["offset": end, "errorsSeen": errorsSeen]
    }

    /// `writable.abort()`: drops output not yet transmitted and moves the write cursor to at least `offset`,
    /// so a held or resent write of the discarded bytes is a duplicate and never reaches the device.
    private func flushOutput(origin: String, _ id: PortID, offset: Int) async throws(BridgeError) -> [String: any Sendable] {
        let link = try openLink(origin: origin, id)
        link.txGeneration += 1
        link.txEnd = max(link.txEnd, offset)
        link.txFailure = nil
        let tail = link.txTail
        await discardOutput(link)
        // A write that passed its generation check just before the bump may have reached the port after the
        // first discard; once the queue has settled, a second discard catches it.
        await tail?.value
        await discardOutput(link)
        if let key = connections[id], let stream = streams[key] { stream.writers.wake() }
        return ["offset": link.txEnd]
    }

    private func discardOutput(_ link: SerialLink) async {
        do {
            try await link.port.discardOutput()
        } catch {
            log.notice("discarding output failed: \(error.description, privacy: .public)")
        }
    }

    /// `writable.close()`: held until every byte before `offset` has been written and transmitted.
    private func drain(origin: String, _ id: PortID, offset: Int, waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        let link = try openLink(origin: origin, id)
        guard offset <= link.txEnd else {
            throw BridgeError(.invalidStateError, "drain at \(offset) is past stream end \(link.txEnd)")
        }
        if link.drainedThrough >= offset { return ["drained": true] }
        if let failure = link.txFailure ?? link.drainFailure { throw failure }
        if link.draining == nil || link.draining!.through < offset {
            let through = link.txEnd
            let tail = link.txTail
            let port = link.port
            let token = link.token
            link.draining = (through, Task { [weak self] in
                await tail?.value
                var failure: SerialError?
                do throws(SerialError) {
                    try await port.drain()
                } catch {
                    failure = error
                }
                await self?.drained(token: token, through: through, failure: failure)
            })
        }
        await wait(on: link.drainers, ms: waitMs)
        if let key = connections[id], let stream = streams[key], stream.closed { throw stream.closeReason }
        if link.drainedThrough >= offset { return ["drained": true] }
        if let failure = link.txFailure ?? link.drainFailure { throw failure }
        return ["drained": false]
    }

    private func drained(token: UInt64, through: Int, failure: SerialError?) {
        guard let (_, link) = link(token: token) else { return }
        if link.draining?.through == through { link.draining = nil }
        if let failure, failure.kind != .abort {
            link.drainFailure = Self.bridgeError(failure)
        } else if failure == nil {
            link.drainedThrough = max(link.drainedThrough, through)
        }
        link.drainers.wake()
    }

    // MARK: Hotplug events

    /// Every port granted to the origin, with whether its device is present and its device epoch: what
    /// serial.watch compares and replies. Lists only the origin's own grants, never other devices.
    private func watchedPorts(origin: String) -> [PortID: (entry: [String: any Sendable], state: WatchedState)] {
        let present = Set(env.devices.devices.map(\.id))
        var out: [PortID: (entry: [String: any Sendable], state: WatchedState)] = [:]
        for grant in env.grants.grants(origin: origin) {
            let state = WatchedState(epoch: deviceEpochs[grant.device] ?? 0, connected: present.contains(grant.device))
            var entry = Self.portEntry(grant)
            entry["epoch"] = state.epoch
            entry["connected"] = state.connected
            out[grant.id] = (entry, state)
        }
        return out
    }

    private func watch(origin: String, known: [PortID: WatchedState], waitMs: Int) async -> [[String: any Sendable]] {
        observeDevices()
        // Any device or grant change wakes every watcher; one whose origin's list is unchanged waits on, so
        // an origin cannot observe hotplug of devices it holds no grant for.
        let deadline = clock.now + .milliseconds(min(waitMs, limits.maxWaitMs))
        var current = watchedPorts(origin: origin)
        while current.mapValues(\.state) == known {
            let ms = Self.milliseconds(deadline - clock.now)
            guard ms > 0 else { break }
            await wait(on: watchers, ms: ms)
            current = watchedPorts(origin: origin)
        }
        return current.values.map(\.entry)
    }

    private func observeDevices() {
        guard deviceObserver == nil else { return }
        presentDevices = Set(env.devices.devices.map(\.id))
        deviceObserver = env.devices.addObserver { [weak self] in
            Task { await self?.devicesChanged() }
        }
    }

    private func devicesChanged() {
        let present = Set(env.devices.devices.map(\.id))
        for identity in present.subtracting(presentDevices) { deviceEpochs[identity, default: 0] += 1 }
        presentDevices = present
        watchers.wake()
    }

    /// Parks the caller until the group is woken or `ms` elapses.
    private func wait(on group: WaitGroup, ms: Int) async {
        let ms = min(ms, limits.maxWaitMs)
        guard ms > 0 else { return }
        let token = nextToken
        nextToken += 1
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.waiters[token] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(ms), tolerance: .milliseconds(50))
                await self?.expireWatcher(token)
            }
        }
    }

    private func expireWatcher(_ token: UInt64) {
        watchers.wake(token)
    }
    /// Parks the caller until woken or `ms` elapses. A newer waiter on the same slot supersedes (wakes) the
    /// older one, so a resent request never leaves its predecessor parked.
    private func wait(on slot: Slot, ms: Int) async {
        let ms = min(ms, limits.maxWaitMs)
        guard ms > 0 else { return }
        let token = nextToken
        nextToken += 1
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            slot.wake()
            slot.token = token
            slot.continuation = continuation
            timers[token] = slot
            Task { [weak self] in
                // Default timer leeway added 5-6% to long holds in testing (90 s became 95.3 s), enough to
                // overrun the extension's timeout margin; holds must end on time.
                try? await Task.sleep(for: .milliseconds(ms), tolerance: .milliseconds(50))
                await self?.expire(token)
            }
        }
    }

    private func expire(_ token: UInt64) {
        guard let slot = timers.removeValue(forKey: token) else { return }
        if slot.token == token { slot.wake() }
    }

    private func sweep() {
        let now = clock.now
        for (key, stream) in streams where stream.lastUsed < now - limits.idleTimeout {
            for port in teardown(key, reason: BridgeError(.invalidStateError, "stream closed after idling")) {
                Task { await port.close() }
            }
        }
        choices = choices.filter { _, choice in
            guard let finished = choice.finishedAt else { return true }
            return now - finished < limits.chooserResultRetention
        }
    }

    private static func bridgeError(_ error: SerialError) -> BridgeError {
        // TypeError (invalid options) cannot cross the bridge; the schema admits only valid options, so it
        // means a request the polyfill should have rejected.
        BridgeError(ErrorName(rawValue: error.kind.rawValue) ?? .dataError, error.message)
    }
}

