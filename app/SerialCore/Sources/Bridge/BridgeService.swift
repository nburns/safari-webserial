import Foundation

/// The app's end of the bridge: takes one request (JSON bytes relayed by the appex) and produces one reply.
/// Treats every request as untrusted input. Streams are scoped to the origin that opened them.
public actor BridgeService {
    public struct Limits: Sendable {
        /// The app's ceiling for one chunk; hello negotiates min(this, the extension's ceiling). A latency
        /// budget, not a Safari limit (ADR 0007).
        public var maxChunkBytes = 1024 * 1024
        /// Longest the app holds a read (or a write waiting for credit) before replying empty (ADR 0007).
        public var maxWaitMs = 20_000
        public var loopbackCapacity = 1024 * 1024
        public var maxStreamsPerOrigin = 16
        public var maxStreams = 64
        /// Streams nobody has touched for this long are closed (pages that went away without closing).
        public var idleTimeout: Duration = .seconds(300)

        public init() {}
    }

    private final class Slot {
        var token: UInt64 = 0
        var continuation: CheckedContinuation<Void, Never>?

        func wake() {
            continuation?.resume()
            continuation = nil
        }
    }

    private final class Stream {
        var bytes: ByteStream
        var lastUsed: ContinuousClock.Instant
        var closed = false
        let readers = Slot()
        let writers = Slot()

        init(capacity: Int, now: ContinuousClock.Instant) {
            bytes = ByteStream(capacity: capacity)
            lastUsed = now
        }
    }

    private struct Key: Hashable {
        let origin: String
        let stream: StreamID
    }

    private let limits: Limits
    private let clock = ContinuousClock()
    private var streams: [Key: Stream] = [:]
    private var nextToken: UInt64 = 1
    /// Pending hold timers by waiter token; kept here so the timer task only carries a Sendable token.
    private var timers: [UInt64: Slot] = [:]

    public init(limits: Limits = Limits()) {
        self.limits = limits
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

    private func perform(_ request: Request) async throws(BridgeError) -> [String: any Sendable] {
        sweepIdle()
        // Per-origin insecure-context exceptions arrive with the grant store in M3.
        if let origin = request.origin, !Origin.isPotentiallyTrustworthy(origin) {
            throw BridgeError(.securityError, "Web Serial requires a secure context")
        }
        switch request {
        case let .hello(maxChunkBytes):
            return ["maxChunkBytes": min(maxChunkBytes, limits.maxChunkBytes), "maxWaitMs": limits.maxWaitMs]
        case let .echo(_, data):
            return ["data": data.base64EncodedString()]
        case let .loopbackOpen(origin, id):
            return ["credit": try open(Key(origin: origin, stream: id)).bytes.credit]
        case let .streamWrite(origin, id, offset, data, waitMs):
            return try await write(Key(origin: origin, stream: id), offset: offset, data: data, waitMs: waitMs)
        case let .streamRead(origin, id, offset, maxBytes, waitMs):
            return try await read(Key(origin: origin, stream: id), offset: offset, maxBytes: maxBytes, waitMs: waitMs)
        case let .streamClose(origin, id):
            close(Key(origin: origin, stream: id))
            return [:]
        }
    }

    private func open(_ key: Key) throws(BridgeError) -> Stream {
        if let existing = streams[key] {
            existing.lastUsed = clock.now
            return existing
        }
        guard streams.count < limits.maxStreams,
              streams.keys.count(where: { $0.origin == key.origin }) < limits.maxStreamsPerOrigin
        else {
            throw BridgeError(.invalidStateError, "too many open streams")
        }
        let stream = Stream(capacity: limits.loopbackCapacity, now: clock.now)
        streams[key] = stream
        return stream
    }

    private func lookup(_ key: Key) throws(BridgeError) -> Stream {
        guard let stream = streams[key] else { throw BridgeError(.invalidStateError, "stream is not open") }
        stream.lastUsed = clock.now
        return stream
    }

    private func close(_ key: Key) {
        guard let stream = streams.removeValue(forKey: key) else { return }
        stream.closed = true
        stream.readers.wake()
        stream.writers.wake()
    }

    private func write(_ key: Key, offset: Int, data: Data, waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        guard data.count <= limits.maxChunkBytes else {
            throw BridgeError(.dataError, "write of \(data.count) bytes exceeds maxChunkBytes \(limits.maxChunkBytes)")
        }
        let stream = try lookup(key)
        // An empty write is a request for credit; a fully duplicate write is answered at once.
        if stream.bytes.credit == 0, data.isEmpty || offset + data.count > stream.bytes.end {
            await wait(on: stream.writers, ms: waitMs)
            if stream.closed { throw BridgeError(.invalidStateError, "stream closed") }
        }
        if try stream.bytes.write(offset: offset, data: data) > 0 { stream.readers.wake() }
        return ["offset": stream.bytes.end, "credit": stream.bytes.credit]
    }

    private func read(_ key: Key, offset: Int, maxBytes: Int, waitMs: Int) async throws(BridgeError) -> [String: any Sendable] {
        let stream = try lookup(key)
        guard try stream.bytes.acknowledge(through: offset) else {
            return ["offset": offset, "data": ""]
        }
        stream.writers.wake()
        if stream.bytes.available(from: offset) == 0 {
            await wait(on: stream.readers, ms: waitMs)
            if stream.closed { throw BridgeError(.invalidStateError, "stream closed") }
        }
        let data = stream.bytes.read(from: offset, max: min(maxBytes, limits.maxChunkBytes))
        return ["offset": offset, "data": data.base64EncodedString()]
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

    private func sweepIdle() {
        let cutoff = clock.now - limits.idleTimeout
        for (key, stream) in streams where stream.lastUsed < cutoff {
            close(key)
        }
    }
}
