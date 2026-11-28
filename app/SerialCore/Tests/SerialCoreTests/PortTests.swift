import Darwin
import Foundation
import Testing
@testable import SerialCore
import TestSupport

private let runningOnCI = ProcessInfo.processInfo.environment["CI"] != nil

@Test func socatIsInstalledWhereRequired() {
    // Locally the PTY suite skips without socat; CI must not silently skip it.
    #expect(PTYPair.isAvailable || !runningOnCI, "socat is required on CI (brew install socat)")
}

/// SerialPort against socat PTY pairs. Serialized: LatencyActivity is process-wide.
@Suite(.serialized, .enabled(if: PTYPair.isAvailable, "socat not installed"), .timeLimit(.minutes(1)))
struct PortTests {
    private let options = SerialOptions(baudRate: 115_200)

    private func openPair(
        _ first: SerialOptions? = nil,
        configuration: SerialPort.Configuration = SerialPort.Configuration()
    ) async throws -> (pair: PTYPair, a: SerialPort, b: SerialPort) {
        let pair = try PTYPair()
        let a = try await SerialPort.open(path: pair.first, options: first ?? options, configuration: configuration)
        let b = try await SerialPort.open(path: pair.second, options: options)
        return (pair, a, b)
    }

    // LatencyActivity is a process-wide singleton; a prior test's port may still be releasing it
    // asynchronously (close() releases on a background queue, deinit on dealloc). Tests run serially
    // (make test uses --no-parallel), so once it drains to idle nothing re-acquires it here.
    private func awaitLatencyActivityIdle() async throws {
        for _ in 0..<200 where LatencyActivity.shared.isActive { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func bytesFlowBothWays() async throws {
        let (pair, a, b) = try await openPair()
        try await a.write(Data("ping".utf8))
        #expect(try await b.read(exactly: 4) == Data("ping".utf8))
        try await b.write(Data("pong".utf8))
        #expect(try await a.read(exactly: 4) == Data("pong".utf8))
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func everyByteValueSurvivesErrorMarking() async throws {
        let (pair, a, b) = try await openPair()
        // Includes the PARMRK marker sequences as data: FF FF, FF 00 00, FF 00 X.
        let payload = Data((0...255).map { UInt8($0) } + [0xFF, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x00, 0x41, 0xFF])
        try await b.write(payload)
        #expect(try await a.read(exactly: payload.count) == payload)
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func largeTransferUsesWriteBackpressure() async throws {
        let (pair, a, b) = try await openPair()
        let payload = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        async let sent: Void = a.write(payload)
        let received = try await b.read(exactly: payload.count, timeout: .seconds(30))
        try await sent
        #expect(received == payload)
        try await a.drain()
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func holdsTheDeviceExclusively() async throws {
        let (pair, a, b) = try await openPair()
        let second = await #expect(throws: SerialError.self) {
            try await SerialPort.open(path: pair.first, options: options)
        }
        #expect(second?.kind == .network)
        #expect(second?.posixCode == EWOULDBLOCK)
        await a.close()
        let reopened = try await SerialPort.open(path: pair.first, options: options)
        await reopened.close()
        await b.close()
    }

    @Test func reopensWithDifferentSettings() async throws {
        let (pair, a, b) = try await openPair(SerialOptions(baudRate: 9600))
        #expect(speed(of: try kernelAttributes(pair.first)) == 9600)
        await a.close()
        let framed = SerialOptions(baudRate: 57600, dataBits: .seven, stopBits: .two, parity: .even, flowControl: .hardware)
        let reopened = try await SerialPort.open(path: pair.first, options: framed)
        let t = try kernelAttributes(pair.first)
        #expect(speed(of: t) == 57600)
        #expect(t.c_cflag & tcflag_t(CSIZE) == tcflag_t(CS7))
        #expect(t.c_cflag & tcflag_t(PARENB | PARODD | CSTOPB | CRTSCTS) == tcflag_t(PARENB | CSTOPB | CRTSCTS))
        try await b.write(Data("after reopen".utf8))
        #expect(try await reopened.read(exactly: 12) == Data("after reopen".utf8))
        await reopened.close()
        await b.close()
    }

    @Test func readTimesOutAndIsSuperseded() async throws {
        let (pair, a, b) = try await openPair()
        let start = ContinuousClock.now
        #expect(try await a.read(maxBytes: 10, timeout: .milliseconds(100)) == .noData)
        #expect(ContinuousClock.now - start >= .milliseconds(100))

        async let older = a.read(maxBytes: 10, timeout: .seconds(10))
        try await Task.sleep(for: .milliseconds(100))
        async let newer = a.read(maxBytes: 10, timeout: .seconds(10))
        #expect(try await older == .noData)
        try await b.write(Data([42]))
        #expect(try await newer == .data(Data([42])))
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func cancellingAReadAbortsIt() async throws {
        let (pair, a, b) = try await openPair()
        let reader = Task { try await a.read(maxBytes: 10) }
        try await Task.sleep(for: .milliseconds(50))
        reader.cancel()
        let error = await #expect(throws: SerialError.self) { try await reader.value }
        #expect(error?.kind == .abort)
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func overrunWithoutFlowControlIsReportedInPlace() async throws {
        var configuration = SerialPort.Configuration()
        configuration.receiveCapacity = 16
        let (pair, a, b) = try await openPair(configuration: configuration)
        try await b.write(Data(repeating: 7, count: 64))
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await a.read(exactly: 16) == Data(repeating: 7, count: 16))
        let overrun = await #expect(throws: SerialError.self) { try await a.read(maxBytes: 64, timeout: .seconds(1)) }
        #expect(overrun?.kind == .bufferOverrun)
        try await b.write(Data([1, 2, 3]))
        #expect(try await a.read(exactly: 3) == Data([1, 2, 3]))
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func hardwareFlowControlBackpressuresInsteadOfDropping() async throws {
        var configuration = SerialPort.Configuration()
        configuration.receiveCapacity = 1024
        let (pair, a, b) = try await openPair(SerialOptions(baudRate: 115_200, flowControl: .hardware), configuration: configuration)
        let payload = Data((0..<(256 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        async let sent: Void = b.write(payload)
        try await Task.sleep(for: .milliseconds(300))
        let received = try await a.read(exactly: payload.count, timeout: .seconds(30))
        try await sent
        #expect(received == payload)
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func disconnectIsFatalAfterBufferedBytes() async throws {
        let (pair, a, b) = try await openPair()
        try await b.write(Data("last words".utf8))
        try await Task.sleep(for: .milliseconds(200))
        pair.disconnect()
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await a.read(exactly: 10) == Data("last words".utf8))
        let readError = await #expect(throws: SerialError.self) { try await a.read(maxBytes: 10) }
        #expect(readError?.kind == .network)
        let again = await #expect(throws: SerialError.self) { try await a.read(maxBytes: 10) }
        #expect(again?.kind == .network)
        let writeError = await #expect(throws: SerialError.self) { try await a.write(Data([1])) }
        #expect(writeError?.kind == .network)
        await a.close()
        await b.close()
    }

    @Test func discardInputDropsUnreadBytes() async throws {
        let (pair, a, b) = try await openPair()
        try await b.write(Data("stale".utf8))
        try await Task.sleep(for: .milliseconds(200))
        try await a.discardInput()
        #expect(try await a.read(maxBytes: 10, timeout: .milliseconds(200)) == .noData)
        try await b.write(Data("fresh".utf8))
        #expect(try await a.read(exactly: 5) == Data("fresh".utf8))
        try await a.discardOutput()
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func closedPortRejectsOperations() async throws {
        let (pair, a, b) = try await openPair()
        await a.close()
        await a.close()
        for operation in [
            { try await a.write(Data([1])) },
            { _ = try await a.read(maxBytes: 1) },
            { try await a.drain() },
            { try await a.setSignals(OutputSignals(dataTerminalReady: true)) },
        ] as [@Sendable () async throws -> Void] {
            let error = await #expect(throws: SerialError.self) { try await operation() }
            #expect(error?.kind == .invalidState)
        }
        await b.close()
        _ = pair
    }

    @Test func closeEndsPendingOperations() async throws {
        let (pair, a, b) = try await openPair()
        let pending = Task { try await a.read(maxBytes: 1) }
        try await Task.sleep(for: .milliseconds(50))
        await a.close()
        let error = await #expect(throws: SerialError.self) { try await pending.value }
        #expect(error?.kind == .abort)
        await b.close()
        _ = pair
    }

    @Test func breakTogglesOnAPTY() async throws {
        let (pair, a, b) = try await openPair()
        try await a.setSignals(OutputSignals(break: true))
        try await a.setSignals(OutputSignals(break: false))
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func modemLinesAndCustomRatesDegradeOnPTYs() async throws {
        // PTYs have no modem lines and no IOSSIOSPEED; both fail cleanly with ENOTTY. The fake-terminal
        // tests below cover the mapping, and HardwareTests cover a real adapter.
        let (pair, a, b) = try await openPair()
        let signals = await #expect(throws: SerialError.self) { try await a.signals() }
        #expect(signals?.kind == .network)
        #expect(signals?.posixCode == ENOTTY)
        await a.close()
        let custom = await #expect(throws: SerialError.self) {
            try await SerialPort.open(path: pair.first, options: SerialOptions(baudRate: 250_000))
        }
        #expect(custom?.posixCode == ENOTTY)
        // A failed open must not leave the device locked.
        let reopened = try await SerialPort.open(path: pair.first, options: options)
        await reopened.close()
        await b.close()
    }

    @Test func signalsMapToModemBits() async throws {
        let fake = FakeTerminal(modemState: TIOCM_CTS | TIOCM_DSR)
        var configuration = SerialPort.Configuration()
        configuration.makeTerminal = { _ in fake }
        let (pair, a, b) = try await openPair(configuration: configuration)
        try await a.setSignals(OutputSignals(dataTerminalReady: true, requestToSend: false))
        try await a.setSignals(OutputSignals(break: true))
        #expect(fake.calls.suffix(3) == [
            .modemBits(TIOCM_DTR, asserted: true), .modemBits(TIOCM_RTS, asserted: false), .setBreak(true),
        ])
        let input = try await a.signals()
        #expect(input == InputSignals(dataCarrierDetect: false, clearToSend: true, ringIndicator: false, dataSetReady: true))
        await #expect(throws: SerialError.self) { try await a.setSignals(OutputSignals()) }
        await a.close()
        await b.close()
        _ = pair
    }

    @Test func customRateGoesThroughIOSSIOSPEED() async throws {
        let fake = FakeTerminal()
        var configuration = SerialPort.Configuration()
        configuration.makeTerminal = { _ in fake }
        let pair = try PTYPair()
        let custom = try await SerialPort.open(path: pair.first, options: SerialOptions(baudRate: 250_000), configuration: configuration)
        await custom.close()
        #expect(fake.calls == [.setAttributes, .customSpeed(250_000)])
        let standard = FakeTerminal()
        configuration.makeTerminal = { _ in standard }
        let port = try await SerialPort.open(path: pair.first, options: SerialOptions(baudRate: 115_200), configuration: configuration)
        await port.close()
        #expect(standard.calls == [.setAttributes])
    }

    @Test func appNapIsHeldWhilePortsAreOpen() async throws {
        try await awaitLatencyActivityIdle()
        #expect(!LatencyActivity.shared.isActive)
        let (pair, a, b) = try await openPair()
        #expect(LatencyActivity.shared.isActive)
        await a.close()
        #expect(LatencyActivity.shared.isActive)
        await b.close()
        try await awaitLatencyActivityIdle()
        #expect(!LatencyActivity.shared.isActive)
        _ = pair
    }
}
