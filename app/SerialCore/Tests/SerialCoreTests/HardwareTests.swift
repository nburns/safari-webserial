import Foundation
import Testing
@testable import SerialCore

/// Real-adapter checks for what PTYs cannot exercise (modem lines, IOSSIOSPEED, USB identity, hotplug).
/// Skipped unless WEBSERIAL_HW_PORT names a /dev/cu.* device; run through scripts/hardware-test.sh.
/// Opening a port toggles DTR/RTS, which resets boards with auto-reset circuits (ESP32, Arduino).
private enum Hardware {
    static let environment = ProcessInfo.processInfo.environment
    static let port = environment["WEBSERIAL_HW_PORT"]
    static let loopback = environment["WEBSERIAL_HW_LOOPBACK"] == "1"
    static let replug = environment["WEBSERIAL_HW_REPLUG"] == "1"
    static let esp32 = environment["WEBSERIAL_HW_ESP32"] == "1"
}

@Suite(.serialized, .enabled(if: Hardware.port != nil, "set WEBSERIAL_HW_PORT to run"), .timeLimit(.minutes(3)))
struct HardwareTests {
    private var path: String { Hardware.port! }

    @Test func enumerationReportsUSBDescriptor() throws {
        let device = try #require(try SerialDevice.enumerate().first { $0.path == path })
        let usb = try #require(device.usb, "\(path) has no USB ancestor")
        print("""
            \(path): VID 0x\(String(usb.vendorID, radix: 16)) PID 0x\(String(usb.productID, radix: 16)) \
            serial \(usb.serialNumber ?? "-") product \(usb.product ?? "-") manufacturer \(usb.manufacturer ?? "-") \
            interface \(usb.interfaceNumber.map(String.init) ?? "-") location \(usb.locationID.map { String($0, radix: 16) } ?? "-")
            identity \(device.id)
            """)
        #expect(device.id != .path(path))
    }

    @Test func modemSignalsAndBreak() async throws {
        let port = try await SerialPort.open(path: path, options: SerialOptions(baudRate: 115_200))
        try await port.setSignals(OutputSignals(dataTerminalReady: false, requestToSend: false))
        try await port.setSignals(OutputSignals(dataTerminalReady: true, requestToSend: true))
        let input = try await port.signals()
        print("\(path) input signals: \(input)")
        try await port.setSignals(OutputSignals(break: true))
        try await Task.sleep(for: .milliseconds(50))
        try await port.setSignals(OutputSignals(break: false))
        await port.close()
    }

    @Test func excludesEveryOtherOpener() async throws {
        let port = try await SerialPort.open(path: path, options: SerialOptions(baudRate: 115_200))
        let locked = await #expect(throws: SerialError.self) {
            try await SerialPort.open(path: path, options: SerialOptions(baudRate: 115_200))
        }
        // Real drivers check TIOCEXCL (EBUSY) before the flock (EWOULDBLOCK) is consulted.
        #expect(locked?.kind == .network)
        #expect(locked?.posixCode == EBUSY || locked?.posixCode == EWOULDBLOCK)
        // TIOCEXCL: even an opener that ignores flock (screen, cu) is refused by the driver.
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        let code = errno
        if fd >= 0 { close(fd) }
        #expect(fd < 0 && code == EBUSY, "plain open got fd \(fd), errno \(code)")
        await port.close()
    }

    @Test(.enabled(if: Hardware.esp32, "set WEBSERIAL_HW_ESP32=1 with an ESP32 dev board attached"))
    func esp32BootLogArrivesAfterReset() async throws {
        let port = try await SerialPort.open(path: path, options: SerialOptions(baudRate: 115_200))
        // Auto-reset circuit: RTS drives EN low (reset), DTR drives IO0; release both to boot normally.
        try await port.setSignals(OutputSignals(dataTerminalReady: false, requestToSend: true))
        try await Task.sleep(for: .milliseconds(100))
        try await port.discardInput()
        try await port.setSignals(OutputSignals(requestToSend: false))
        var log = Data()
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            switch try await port.read(maxBytes: 4096, timeout: deadline - ContinuousClock.now) {
            case let .data(chunk): log.append(chunk)
            case .noData: break
            }
        }
        await port.close()
        print("ESP32 boot log (\(log.count) bytes):\n\(String(decoding: log.prefix(400), as: UTF8.self))")
        #expect(String(decoding: log, as: UTF8.self).contains("rst:"))
    }

    @Test(arguments: [250_000, 921_600, 1_500_000])
    func customBaudRates(rate: Int) async throws {
        let port = try await SerialPort.open(path: path, options: SerialOptions(baudRate: rate))
        await port.close()
    }

    @Test(.enabled(if: Hardware.loopback, "set WEBSERIAL_HW_LOOPBACK=1 with TX jumpered to RX"))
    func loopbackAtSeveralSettings() async throws {
        for options in [
            SerialOptions(baudRate: 9600),
            SerialOptions(baudRate: 115_200, dataBits: .seven, stopBits: .two, parity: .even),
            SerialOptions(baudRate: 921_600),
        ] {
            let port = try await SerialPort.open(path: path, options: options)
            let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) }.map { options.dataBits == .seven ? $0 & 0x7F : $0 })
            async let sent: Void = port.write(payload)
            let echoed = try await port.read(exactly: payload.count, timeout: .seconds(20))
            try await sent
            try await port.drain()
            #expect(echoed == payload, "loopback at \(options)")
            await port.close()
        }
    }

    @Test(.enabled(if: Hardware.replug, "set WEBSERIAL_HW_REPLUG=1 and unplug/replug when prompted"))
    func identitySurvivesReplug() async throws {
        let original = try #require(try SerialDevice.enumerate().first { $0.path == path })
        let events = AsyncStream<DeviceMonitor.Event>.makeStream()
        let monitor = try DeviceMonitor.start { events.continuation.yield($0) }
        defer { monitor.stop() }
        print(">>> Unplug \(path) now (60 s).")
        var iterator = events.stream.makeAsyncIterator()
        var gone = false
        var back: SerialDevice?
        let deadline = ContinuousClock.now + .seconds(120)
        while back == nil, ContinuousClock.now < deadline, let event = await iterator.next() {
            switch event {
            case let .disconnected(device) where device.id == original.id:
                gone = true
                print(">>> Disconnected. Plug it back in (any USB port if it has a serial number).")
            case let .connected(device) where gone && device.id == original.id:
                back = device
            default:
                break
            }
        }
        let replugged = try #require(back, "no reconnect with identity \(original.id)")
        print(">>> Reconnected as \(replugged.path), identity \(replugged.id)")
        #expect(replugged.registryID != original.registryID)
        let port = try await SerialPort.open(path: replugged.path, options: SerialOptions(baudRate: 115_200))
        await port.close()
    }
}
