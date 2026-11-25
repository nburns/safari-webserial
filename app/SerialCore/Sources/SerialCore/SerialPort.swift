import Darwin
import Foundation
import os

private let log = Logger(subsystem: "io.burns.webserial", category: "serial")

/// An open serial device. All I/O and state live on one serial dispatch queue; the async methods hop onto
/// it. Reads come from a DispatchSourceRead into a bounded receive buffer, writes go out through a
/// DispatchSourceWrite, and blocking calls (tcdrain, close) run on a second queue so they never stall I/O.
///
/// The device is held exclusively (flock via O_EXLOCK, plus TIOCEXCL) until `close()`. An open port keeps
/// itself alive until it is closed, so callers must close it.
public final class SerialPort: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Bytes buffered in the app until read. Independent of Web Serial's `bufferSize`, which sizes the
        /// page-side streams: this buffer has to cover the bridge's round trip (ADR 0008).
        public var receiveCapacity = 1 << 20
        /// Cap on bytes accepted by `write` and not yet handed to the kernel.
        public var maxPendingWriteBytes = 16 << 20
        var makeTerminal: @Sendable (Int32) -> any TerminalControl = { PosixTerminal(fd: $0) }

        public init() {}
    }

    public enum ReadResult: Sendable, Equatable {
        case data(Data)
        /// Nothing arrived before the wait ended: the timeout elapsed or a newer read superseded this one.
        case noData
    }

    private typealias Completion<Value> = CheckedContinuation<Result<Value, SerialError>, Never>

    /// `releasing`: close(2) is scheduled; it must run exactly once, since a second close could hit a
    /// reused descriptor number.
    private enum Lifecycle { case open, closing, releasing, closed }

    private struct PendingRead {
        let token: ReadToken
        let maxBytes: Int
        let continuation: Completion<ReadResult>
        let timer: (any DispatchSourceTimer)?
    }

    private struct PendingWrite {
        let data: Data
        var written: Int
        let continuation: Completion<Void>
    }

    public let path: String
    public let options: SerialOptions

    private let fd: Int32
    private let terminal: any TerminalControl
    private let configuration: Configuration
    private let queue = DispatchQueue(label: "io.burns.webserial.port", qos: .userInitiated)
    private let blockingQueue = DispatchQueue(label: "io.burns.webserial.port.blocking", qos: .userInitiated)
    private let readChunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 1)

    // Everything below is confined to `queue`.
    private var lifecycle = Lifecycle.open
    /// Set once on disconnect or I/O failure; every later operation fails with it.
    private var failure: SerialError?
    private var received: ReceiveBuffer
    private var decoder: ReceiveDecoder
    private var readSource: (any DispatchSourceRead)?
    private var writeSource: (any DispatchSourceWrite)?
    private var readSourceSuspended = false
    private var writeSourceSuspended = false
    private var sourcesCancelled = false
    private var liveSources = 0
    private var pendingRead: PendingRead?
    private var writes: [PendingWrite] = []
    private var pendingWriteBytes = 0
    private var drainWaiters: [Completion<Void>] = []
    private var drainsInFlight = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    /// Opens and configures the device at `path` (a /dev/cu.* callout device).
    public static func open(
        path: String,
        options: SerialOptions,
        configuration: Configuration = Configuration()
    ) async throws(SerialError) -> SerialPort {
        try options.validate()
        guard configuration.receiveCapacity > 0, configuration.maxPendingWriteBytes > 0 else {
            throw SerialError(.invalidArgument, "buffer capacities must be positive")
        }
        // Some drivers block briefly in open/tcsetattr; keep that off the caller's executor.
        let result: Result<SerialPort, SerialError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(SerialError) {
                    continuation.resume(returning: .success(try SerialPort(path: path, options: options, configuration: configuration)))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }

    private init(path: String, options: SerialOptions, configuration: Configuration) throws(SerialError) {
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_EXLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == EWOULDBLOCK || code == EBUSY {
                throw SerialError(.network, "\(path) is already open", posixCode: code)
            }
            throw SerialError.posix("open \(path)", code)
        }
        let terminal = configuration.makeTerminal(fd)
        do throws(SerialError) {
            // O_EXLOCK only excludes other flock users; TIOCEXCL makes the driver refuse every other open.
            guard ioctl(fd, IOCtl.exclusive) == 0 else { throw SerialError.posix("TIOCEXCL") }
            var attributes = try terminal.attributes()
            LineSettings.apply(options, to: &attributes)
            try terminal.setAttributes(attributes)
            if LineSettings.needsCustomSpeed(options.baudRate) {
                try terminal.setCustomSpeed(options.baudRate)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }

        self.path = path
        self.options = options
        self.fd = fd
        self.terminal = terminal
        self.configuration = configuration
        received = ReceiveBuffer(capacity: configuration.receiveCapacity)
        decoder = ReceiveDecoder(parityEnabled: options.parity != .none)
        LatencyActivity.shared.acquire()
        queue.sync { startSources() }
    }

    deinit {
        // Reached without close() only after a fatal error cancelled the sources.
        if lifecycle != .closed {
            Darwin.close(fd)
            LatencyActivity.shared.release()
        }
        readChunk.deallocate()
    }

    // MARK: Reading

    /// Waits for received bytes (at most `maxBytes`) and returns them. A non-fatal receive error (break,
    /// parity, framing, overrun) is thrown once, at its position in the byte stream; a fatal one (disconnect)
    /// is thrown after the bytes received before it, and then by every later call.
    /// `timeout` nil waits indefinitely. Task cancellation ends the wait with AbortError.
    public func read(maxBytes: Int, timeout: Duration? = nil) async throws(SerialError) -> ReadResult {
        guard maxBytes > 0 else { throw SerialError(.invalidArgument, "maxBytes must be positive") }
        let token = ReadToken()
        let result: Result<ReadResult, SerialError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { self.beginRead(token, maxBytes: maxBytes, timeout: timeout, continuation) }
            }
        } onCancel: {
            token.cancel()
            queue.async { self.endRead(token, with: .failure(SerialError(.abort, "read cancelled"))) }
        }
        return try result.get()
    }

    /// Drops everything received and not yet read (Web Serial `readable.cancel()`). A pending read ends
    /// with AbortError.
    public func discardInput() async throws(SerialError) {
        try await onQueue { () throws(SerialError) in
            try self.ensureOpen()
            self.received.removeAll()
            self.decoder.reset()
            if let pending = self.pendingRead {
                self.endRead(pending.token, with: .failure(SerialError(.abort, "input discarded")))
            }
            if self.failure == nil {
                try self.terminal.discard(.input)
                self.resumeReadSourceIfRoom()
            }
        }
    }

    private func beginRead(_ token: ReadToken, maxBytes: Int, timeout: Duration?, _ continuation: Completion<ReadResult>) {
        if token.isCancelled {
            continuation.resume(returning: .failure(SerialError(.abort, "read cancelled")))
            return
        }
        if let ready = takeReceived(max: maxBytes) {
            continuation.resume(returning: ready)
            return
        }
        if let older = pendingRead {
            endRead(older.token, with: .success(.noData))
        }
        if timeout == .zero {
            continuation.resume(returning: .success(.noData))
            return
        }
        var timer: (any DispatchSourceTimer)?
        if let timeout {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + .nanoseconds(Self.nanoseconds(timeout)), leeway: .milliseconds(5))
            source.setEventHandler { self.endRead(token, with: .success(.noData)) }
            source.activate()
            timer = source
        }
        pendingRead = PendingRead(token: token, maxBytes: maxBytes, continuation: continuation, timer: timer)
    }

    private func endRead(_ token: ReadToken, with result: Result<ReadResult, SerialError>) {
        guard let pending = pendingRead, pending.token === token else { return }
        pendingRead = nil
        pending.timer?.cancel()
        pending.continuation.resume(returning: result)
    }

    private func serveReader() {
        guard let pending = pendingRead, let ready = takeReceived(max: pending.maxBytes) else { return }
        endRead(pending.token, with: ready)
    }

    private func takeReceived(max: Int) -> Result<ReadResult, SerialError>? {
        if lifecycle != .open { return .failure(Self.closedError) }
        if let next = received.take(max: max) {
            resumeReadSourceIfRoom()
            return next.map { .data($0) }
        }
        return failure.map { .failure($0) }
    }

    private func handleReadable() {
        guard lifecycle == .open, failure == nil else { return }
        var limit = readChunk.count
        if options.flowControl == .hardware {
            // Leave unread bytes in the kernel so the driver deasserts RTS: lossless backpressure.
            limit = min(limit, received.freeSpace)
            if limit == 0 {
                suspendReadSource()
                return
            }
        }
        let n = Darwin.read(fd, readChunk.baseAddress, limit)
        if n > 0 {
            for event in decoder.decode(UnsafeRawBufferPointer(rebasing: readChunk[0..<n])) {
                switch event {
                case let .bytes(data): received.append(data)
                case let .lineError(kind): received.append(SerialError(kind, Self.lineErrorMessage(kind)))
                }
            }
            if options.flowControl == .hardware, received.freeSpace == 0 { suspendReadSource() }
        } else if n == 0 {
            fail(SerialError(.network, "device disconnected"))
        } else {
            let code = errno
            guard code != EAGAIN, code != EINTR else { return }
            fail(SerialError.posix("read", code))
        }
        serveReader()
    }

    // MARK: Writing

    /// Queues `data` and returns once all of it has been handed to the kernel. Writes complete in order.
    public func write(_ data: Data) async throws(SerialError) {
        let result: Result<Void, SerialError> = await withCheckedContinuation { continuation in
            queue.async { self.enqueueWrite(data, continuation) }
        }
        try result.get()
    }

    /// Waits until everything written so far has been transmitted (tcdrain).
    public func drain() async throws(SerialError) {
        let result: Result<Void, SerialError> = await withCheckedContinuation { continuation in
            queue.async {
                do throws(SerialError) {
                    try self.ensureUsable()
                } catch {
                    continuation.resume(returning: .failure(error))
                    return
                }
                if self.writes.isEmpty { self.startDrain(continuation) } else { self.drainWaiters.append(continuation) }
            }
        }
        try result.get()
    }

    /// Drops queued and kernel-buffered output (Web Serial `writable.abort()`). Pending writes end with
    /// AbortError.
    public func discardOutput() async throws(SerialError) {
        try await onQueue { () throws(SerialError) in
            try self.ensureOpen()
            self.failWrites(SerialError(.abort, "output discarded"))
            if self.failure == nil {
                try self.terminal.discard(.output)
                self.suspendWriteSource()
            }
            self.startWaitingDrains()
        }
    }

    private func enqueueWrite(_ data: Data, _ continuation: Completion<Void>) {
        do throws(SerialError) {
            try ensureUsable()
            guard !data.isEmpty else {
                continuation.resume(returning: .success(()))
                return
            }
            guard pendingWriteBytes + data.count <= configuration.maxPendingWriteBytes else {
                throw SerialError(.invalidState, "write buffer full (\(configuration.maxPendingWriteBytes) bytes)")
            }
        } catch {
            continuation.resume(returning: .failure(error))
            return
        }
        writes.append(PendingWrite(data: data, written: 0, continuation: continuation))
        pendingWriteBytes += data.count
        // With earlier writes queued, the write source is already waiting for the device.
        if writes.count == 1 { pumpWrites() }
    }

    private func pumpWrites() {
        while let head = writes.first {
            let n = head.data.withUnsafeBytes { bytes in
                Darwin.write(fd, bytes.baseAddress! + head.written, bytes.count - head.written)
            }
            if n > 0 {
                writes[0].written += n
                pendingWriteBytes -= n
                if writes[0].written == head.data.count {
                    writes.removeFirst().continuation.resume(returning: .success(()))
                }
                continue
            }
            let code = errno
            if n < 0, code == EINTR { continue }
            if n == 0 || code == EAGAIN {
                resumeWriteSource()
                return
            }
            fail(SerialError.posix("write", code))
            return
        }
        suspendWriteSource()
        startWaitingDrains()
    }

    private func failWrites(_ error: SerialError) {
        let failed = writes
        writes.removeAll()
        pendingWriteBytes = 0
        for write in failed { write.continuation.resume(returning: .failure(error)) }
    }

    private func startWaitingDrains() {
        guard writes.isEmpty else { return }
        let waiting = drainWaiters
        drainWaiters.removeAll()
        for continuation in waiting { startDrain(continuation) }
    }

    private func startDrain(_ continuation: Completion<Void>) {
        drainsInFlight += 1
        let terminal = terminal
        blockingQueue.async {
            let result: Result<Void, SerialError>
            do throws(SerialError) {
                try terminal.drain()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self.queue.async {
                self.drainsInFlight -= 1
                // close() flushes output to unblock tcdrain, so a drain that returns during close sent nothing.
                continuation.resume(returning: self.lifecycle == .open ? result : .failure(Self.closedError))
                self.finishCloseIfIdle()
            }
        }
    }

    // MARK: Signals

    /// Web Serial `setSignals()`: changes the signals that are present, leaving the rest as they are.
    public func setSignals(_ signals: OutputSignals) async throws(SerialError) {
        guard signals.dataTerminalReady != nil || signals.requestToSend != nil || signals.break != nil else {
            throw SerialError(.invalidArgument, "at least one signal must be given")
        }
        try await onQueue { () throws(SerialError) in
            try self.ensureUsable()
            if let dtr = signals.dataTerminalReady { try self.terminal.setModemBits(TIOCM_DTR, asserted: dtr) }
            if let rts = signals.requestToSend { try self.terminal.setModemBits(TIOCM_RTS, asserted: rts) }
            if let brk = signals.break { try self.terminal.setBreak(brk) }
        }
    }

    /// Web Serial `getSignals()`.
    public func signals() async throws(SerialError) -> InputSignals {
        try await onQueue { () throws(SerialError) in
            try self.ensureUsable()
            let bits = try self.terminal.modemBits()
            return InputSignals(
                dataCarrierDetect: bits & TIOCM_CAR != 0,
                clearToSend: bits & TIOCM_CTS != 0,
                ringIndicator: bits & TIOCM_RNG != 0,
                dataSetReady: bits & TIOCM_DSR != 0
            )
        }
    }

    // MARK: Closing

    /// Releases the device. Pending reads, writes and drains end with AbortError; queued output is
    /// discarded. Idempotent.
    public func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { self.beginClose(continuation) }
        }
    }

    private func beginClose(_ continuation: CheckedContinuation<Void, Never>) {
        switch lifecycle {
        case .closed:
            continuation.resume()
            return
        case .closing, .releasing:
            closeWaiters.append(continuation)
            return
        case .open:
            break
        }
        lifecycle = .closing
        closeWaiters.append(continuation)
        let aborted = SerialError(.abort, "port closed")
        if let pending = pendingRead { endRead(pending.token, with: .failure(aborted)) }
        failWrites(aborted)
        for waiter in drainWaiters { waiter.resume(returning: .failure(aborted)) }
        drainWaiters.removeAll()
        if drainsInFlight > 0 {
            do throws(SerialError) {
                try terminal.discard(.output)
            } catch {
                // tcdrain then returns once the device sends its queue or goes away; close waits for it.
                log.error("flush before close of \(self.path, privacy: .public) failed: \(error.description, privacy: .public)")
            }
        }
        cancelSources()
        finishCloseIfIdle()
    }

    private func finishCloseIfIdle() {
        guard lifecycle == .closing, liveSources == 0, drainsInFlight == 0 else { return }
        lifecycle = .releasing
        let fd = fd
        let path = path
        // close(2) on a tty can wait on the driver; keep it off the I/O queue.
        blockingQueue.async {
            if Darwin.close(fd) != 0 {
                let error = SerialError.posix("close")
                log.error("close of \(path, privacy: .public) failed: \(error.description, privacy: .public)")
            }
            self.queue.async {
                self.lifecycle = .closed
                LatencyActivity.shared.release()
                let waiters = self.closeWaiters
                self.closeWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }
    }

    // MARK: Failure and sources

    /// Records a fatal error: no more I/O, every pending and later operation fails with it. Bytes received
    /// before it stay readable. The descriptor stays open (and the device held) until close().
    private func fail(_ error: SerialError) {
        guard failure == nil else { return }
        failure = error
        cancelSources()
        failWrites(error)
        for waiter in drainWaiters { waiter.resume(returning: .failure(error)) }
        drainWaiters.removeAll()
        serveReader()
    }

    private func startSources() {
        let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        read.setEventHandler { self.handleReadable() }
        read.setCancelHandler { self.sourceCancelled() }
        let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        write.setEventHandler { self.pumpWrites() }
        write.setCancelHandler { self.sourceCancelled() }
        readSource = read
        writeSource = write
        liveSources = 2
        read.activate()
        write.activate()
        write.suspend()
        writeSourceSuspended = true
    }

    private func sourceCancelled() {
        liveSources -= 1
        if liveSources == 0 {
            // Cancel handlers retain self; dropping the sources lets an unclosed, failed port deinit.
            readSource = nil
            writeSource = nil
        }
        finishCloseIfIdle()
    }

    private func cancelSources() {
        guard !sourcesCancelled else { return }
        sourcesCancelled = true
        // A suspended source never delivers its cancel handler.
        if readSourceSuspended { readSource?.resume() }
        if writeSourceSuspended { writeSource?.resume() }
        readSourceSuspended = false
        writeSourceSuspended = false
        readSource?.cancel()
        writeSource?.cancel()
    }

    private func suspendReadSource() {
        guard !sourcesCancelled, !readSourceSuspended else { return }
        readSource?.suspend()
        readSourceSuspended = true
    }

    private func resumeReadSourceIfRoom() {
        guard !sourcesCancelled, readSourceSuspended, received.freeSpace > 0 else { return }
        readSource?.resume()
        readSourceSuspended = false
    }

    private func suspendWriteSource() {
        guard !sourcesCancelled, !writeSourceSuspended else { return }
        writeSource?.suspend()
        writeSourceSuspended = true
    }

    private func resumeWriteSource() {
        guard !sourcesCancelled, writeSourceSuspended else { return }
        writeSource?.resume()
        writeSourceSuspended = false
    }

    // MARK: Helpers

    private static let closedError = SerialError(.invalidState, "port is closed")

    private func ensureOpen() throws(SerialError) {
        guard lifecycle == .open else { throw Self.closedError }
    }

    private func ensureUsable() throws(SerialError) {
        try ensureOpen()
        if let failure { throw failure }
    }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws(SerialError) -> T) async throws(SerialError) -> T {
        let result: Result<T, SerialError> = await withCheckedContinuation { continuation in
            queue.async {
                do throws(SerialError) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }

    private static func lineErrorMessage(_ kind: SerialError.Kind) -> String {
        switch kind {
        case .breakReceived: "break received"
        case .parity: "parity error in received data"
        default: "framing error in received data"
        }
    }

    private static func nanoseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0 else { return 0 }
        // Cap at ~30 years so the conversion cannot overflow.
        return Int(min(seconds, 1_000_000_000)) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
    }
}

/// Identifies one read call so a late timeout or cancellation cannot end a newer read.
private final class ReadToken: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    var isCancelled: Bool { cancelled.withLock { $0 } }

    func cancel() { cancelled.withLock { $0 = true } }
}
