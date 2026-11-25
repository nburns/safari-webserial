import Darwin
import Foundation
import Testing
@testable import SerialCore

@Suite struct Decoding {
    @Test func passesPlainBytesThrough() {
        var decoder = ReceiveDecoder(parityEnabled: false)
        #expect(decoder.decode([1, 2, 3]) == [.bytes(Data([1, 2, 3]))])
    }

    @Test func unescapesDataByteFF() {
        var decoder = ReceiveDecoder(parityEnabled: false)
        #expect(decoder.decode([0x41, 0xFF, 0xFF, 0x42]) == [.bytes(Data([0x41, 0xFF, 0x42]))])
    }

    @Test func reportsBreakAtItsPosition() {
        var decoder = ReceiveDecoder(parityEnabled: false)
        #expect(decoder.decode([1, 0xFF, 0x00, 0x00, 2]) == [.bytes(Data([1])), .lineError(.breakReceived), .bytes(Data([2]))])
    }

    @Test(arguments: [(true, SerialError.Kind.parity), (false, .framing)])
    func classifiesMarkedCharacter(parityEnabled: Bool, kind: SerialError.Kind) {
        var decoder = ReceiveDecoder(parityEnabled: parityEnabled)
        #expect(decoder.decode([0xFF, 0x00, 0x37]) == [.lineError(kind)])
    }

    @Test func carriesMarkersAcrossReads() {
        var decoder = ReceiveDecoder(parityEnabled: false)
        #expect(decoder.decode([9, 0xFF]) == [.bytes(Data([9]))])
        #expect(decoder.decode([0x00]) == [])
        #expect(decoder.decode([0x00, 7]) == [.lineError(.breakReceived), .bytes(Data([7]))])
        #expect(decoder.decode([0xFF]) == [])
        #expect(decoder.decode([0xFF]) == [.bytes(Data([0xFF]))])
    }
}

@Suite struct Buffering {
    @Test func deliversErrorsAtTheirPosition() throws {
        var buffer = ReceiveBuffer(capacity: 100)
        buffer.append(Data([1, 2, 3]))
        buffer.append(SerialError(.breakReceived, "break"))
        buffer.append(Data([4]))
        #expect(try buffer.take(max: 10)?.get() == Data([1, 2, 3]))
        #expect(throws: SerialError(.breakReceived, "break")) { try buffer.take(max: 10)?.get() }
        #expect(try buffer.take(max: 10)?.get() == Data([4]))
        #expect(buffer.take(max: 10) == nil)
    }

    @Test func honoursReadSize() throws {
        var buffer = ReceiveBuffer(capacity: 100)
        buffer.append(Data([1, 2, 3, 4]))
        #expect(try buffer.take(max: 3)?.get() == Data([1, 2, 3]))
        #expect(try buffer.take(max: 3)?.get() == Data([4]))
    }

    @Test func marksOverrunOncePerEpisode() throws {
        var buffer = ReceiveBuffer(capacity: 4)
        buffer.append(Data([1, 2, 3]))
        buffer.append(Data([4, 5, 6]))
        buffer.append(Data([7]))
        #expect(try buffer.take(max: 10)?.get() == Data([1, 2, 3, 4]))
        #expect(throws: SerialError.self) { try buffer.take(max: 10)?.get() }
        #expect(buffer.take(max: 10) == nil)
        buffer.append(Data([8]))
        #expect(try buffer.take(max: 10)?.get() == Data([8]))
    }
}

@Suite struct Settings {
    private func flags(_ options: SerialOptions) -> termios {
        var attributes = termios()
        LineSettings.apply(options, to: &attributes)
        return attributes
    }

    @Test func defaultsAreRaw8N1() {
        let t = flags(SerialOptions(baudRate: 115_200))
        #expect(t.c_cflag & tcflag_t(CSIZE) == tcflag_t(CS8))
        #expect(t.c_cflag & tcflag_t(PARENB | CSTOPB | CRTSCTS) == 0)
        #expect(t.c_cflag & tcflag_t(CREAD | CLOCAL) == tcflag_t(CREAD | CLOCAL))
        #expect(t.c_iflag & tcflag_t(PARMRK | INPCK) == tcflag_t(PARMRK | INPCK))
        #expect(t.c_iflag & tcflag_t(IGNBRK | BRKINT | IGNPAR | ISTRIP | IXON | IXOFF | ICRNL) == 0)
        #expect(t.c_lflag & tcflag_t(ICANON | ECHO | ISIG | IEXTEN) == 0)
        #expect(t.c_oflag & tcflag_t(OPOST) == 0)
        #expect(speed(of: t) == 115_200)
        let cc = withUnsafeBytes(of: t.c_cc) { Array($0) }
        #expect(cc[Int(VMIN)] == 1 && cc[Int(VTIME)] == 0)
    }

    @Test func encodesFraming() {
        let t = flags(SerialOptions(baudRate: 9600, dataBits: .seven, stopBits: .two, parity: .odd, flowControl: .hardware))
        #expect(t.c_cflag & tcflag_t(CSIZE) == tcflag_t(CS7))
        #expect(t.c_cflag & tcflag_t(PARENB | PARODD | CSTOPB) == tcflag_t(PARENB | PARODD | CSTOPB))
        #expect(t.c_cflag & tcflag_t(CRTSCTS) == tcflag_t(CRTSCTS))
        let even = flags(SerialOptions(baudRate: 9600, parity: .even))
        #expect(even.c_cflag & tcflag_t(PARENB | PARODD) == tcflag_t(PARENB))
    }

    @Test func nonStandardRateUsesPlaceholderSpeed() {
        #expect(LineSettings.needsCustomSpeed(250_000))
        #expect(LineSettings.needsCustomSpeed(921_600))
        #expect(!LineSettings.needsCustomSpeed(115_200))
        #expect(speed(of: flags(SerialOptions(baudRate: 250_000))) == speed_t(LineSettings.customRatePlaceholder))
    }

    @Test(arguments: [0, -1, Int(UInt32.max) + 1])
    func rejectsInvalidBaudRate(rate: Int) {
        #expect(throws: SerialError.self) { try SerialOptions(baudRate: rate).validate() }
    }

    @Test func ioctlNumbersMatchHeaders() {
        #expect(IOCtl.exclusive == 0x2000_740D)
        #expect(IOCtl.modemGet == 0x4004_746A)
        #expect(IOCtl.modemSet == 0x8004_746C)
        #expect(IOCtl.modemClear == 0x8004_746B)
        #expect(IOCtl.breakSet == 0x2000_747B)
        #expect(IOCtl.breakClear == 0x2000_747A)
        #expect(IOCtl.customSpeed == 0x8008_5402)
    }
}

@Suite struct Identity {
    private func usb(serial: String?, location: UInt32?, interface: Int? = 0) -> USBDeviceInfo {
        USBDeviceInfo(vendorID: 0x10C4, productID: 0xEA60, serialNumber: serial, manufacturer: "Silicon Labs",
                      product: "CP2102N", interfaceNumber: interface, locationID: location)
    }

    @Test func prefersSerialNumber() {
        let id = DeviceIdentity(path: "/dev/cu.usbserial-1", usb: usb(serial: "ABC", location: 0x0110_0000))
        #expect(id == .usbSerialNumber(vendorID: 0x10C4, productID: 0xEA60, serialNumber: "ABC", interface: 0))
    }

    @Test func survivesReplugToAnotherPortAndPath() {
        let before = DeviceIdentity(path: "/dev/cu.usbserial-1", usb: usb(serial: "ABC", location: 0x0110_0000))
        let after = DeviceIdentity(path: "/dev/cu.usbserial-2", usb: usb(serial: "ABC", location: 0x0220_0000))
        #expect(before == after)
    }

    @Test func fallsBackToLocationWithoutSerialNumber() {
        let id = DeviceIdentity(path: "/dev/cu.wchusbserial1", usb: usb(serial: "", location: 0x0110_0000))
        #expect(id == .usbLocation(vendorID: 0x10C4, productID: 0xEA60, locationID: 0x0110_0000, interface: 0))
    }

    @Test func separatesPortsOfOneMultiPortChip() {
        let a = DeviceIdentity(path: "/dev/cu.usbserial-A", usb: usb(serial: "FT1", location: 1, interface: 0))
        let b = DeviceIdentity(path: "/dev/cu.usbserial-B", usb: usb(serial: "FT1", location: 1, interface: 1))
        #expect(a != b)
    }

    @Test func nonUSBDevicesUsePath() {
        #expect(DeviceIdentity(path: "/dev/cu.debug-console", usb: nil) == .path("/dev/cu.debug-console"))
    }

    @Test func roundTripsThroughCodable() throws {
        let id = DeviceIdentity(path: "/dev/cu.x", usb: usb(serial: "ABC", location: 1))
        let decoded = try JSONDecoder().decode(DeviceIdentity.self, from: JSONEncoder().encode(id))
        #expect(decoded == id)
    }
}

@Suite struct Enumeration {
    @Test func enumeratesCalloutDevices() throws {
        let devices = try SerialDevice.enumerate()
        #expect(devices.allSatisfy { $0.path.hasPrefix("/dev/cu.") })
        #expect(Set(devices.map(\.registryID)).count == devices.count)
    }

    @Test func monitorSnapshotMatchesEnumeration() throws {
        let monitor = try DeviceMonitor.start { _ in }
        defer { monitor.stop() }
        #expect(monitor.devices == (try SerialDevice.enumerate()))
    }
}
