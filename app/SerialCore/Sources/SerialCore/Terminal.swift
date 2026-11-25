import Darwin

/// The device control calls SerialPort makes, one per ioctl/termios call and no logic, so tests can swap
/// in a fake (PTYs reject the modem and custom-speed ioctls).
protocol TerminalControl: Sendable {
    func attributes() throws(SerialError) -> termios
    func setAttributes(_ attributes: termios) throws(SerialError)
    /// IOSSIOSPEED: an arbitrary rate. tcsetattr resets it, so it must follow every setAttributes.
    func setCustomSpeed(_ baudRate: Int) throws(SerialError)
    func modemBits() throws(SerialError) -> Int32
    func setModemBits(_ bits: Int32, asserted: Bool) throws(SerialError)
    func setBreak(_ asserted: Bool) throws(SerialError)
    /// Blocks until the output queue has been transmitted (tcdrain).
    func drain() throws(SerialError)
    func discard(_ queue: FlushQueue) throws(SerialError)
}

enum FlushQueue {
    case input, output

    var tcflushQueue: Int32 {
        switch self {
        case .input: TCIFLUSH
        case .output: TCOFLUSH
        }
    }
}

/// ioctl request numbers. The <sys/ttycom.h> and <IOKit/serial/ioss.h> macros are function-like, so
/// Swift does not import them.
enum IOCtl {
    private static func encode(_ direction: UInt, _ group: Character, _ number: UInt, _ size: Int) -> UInt {
        direction | ((UInt(size) & 0x1fff) << 16) | (UInt(group.asciiValue!) << 8) | number
    }

    private static let void: UInt = 0x2000_0000
    private static let out: UInt = 0x4000_0000
    private static let `in`: UInt = 0x8000_0000

    static let exclusive = encode(void, "t", 13, 0) // TIOCEXCL
    static let modemGet = encode(out, "t", 106, MemoryLayout<Int32>.size) // TIOCMGET
    static let modemClear = encode(`in`, "t", 107, MemoryLayout<Int32>.size) // TIOCMBIC
    static let modemSet = encode(`in`, "t", 108, MemoryLayout<Int32>.size) // TIOCMBIS
    static let breakClear = encode(void, "t", 122, 0) // TIOCCBRK
    static let breakSet = encode(void, "t", 123, 0) // TIOCSBRK
    static let customSpeed = encode(`in`, "T", 2, MemoryLayout<speed_t>.size) // IOSSIOSPEED
}

struct PosixTerminal: TerminalControl {
    let fd: Int32

    func attributes() throws(SerialError) -> termios {
        var attributes = termios()
        guard tcgetattr(fd, &attributes) == 0 else { throw .posix("tcgetattr") }
        return attributes
    }

    func setAttributes(_ attributes: termios) throws(SerialError) {
        var attributes = attributes
        // The CP210x driver sometimes refuses the first tcsetattr after a port was closed at a custom speed
        // (about 1 in 500 opens, EINVAL); the same call succeeds ~10 ms later.
        for attempt in 1...Self.setAttributeAttempts {
            if tcsetattr(fd, TCSANOW, &attributes) == 0 { return }
            guard errno == EINVAL, attempt < Self.setAttributeAttempts else { break }
            usleep(10_000)
        }
        throw .posix("tcsetattr")
    }

    private static let setAttributeAttempts = 4

    func setCustomSpeed(_ baudRate: Int) throws(SerialError) {
        var speed = speed_t(baudRate)
        guard ioctl(fd, IOCtl.customSpeed, &speed) == 0 else { throw .posix("IOSSIOSPEED") }
    }

    func modemBits() throws(SerialError) -> Int32 {
        var bits: Int32 = 0
        guard ioctl(fd, IOCtl.modemGet, &bits) == 0 else { throw .posix("TIOCMGET") }
        return bits
    }

    func setModemBits(_ bits: Int32, asserted: Bool) throws(SerialError) {
        var bits = bits
        let request = asserted ? IOCtl.modemSet : IOCtl.modemClear
        guard ioctl(fd, request, &bits) == 0 else { throw .posix(asserted ? "TIOCMBIS" : "TIOCMBIC") }
    }

    func setBreak(_ asserted: Bool) throws(SerialError) {
        guard ioctl(fd, asserted ? IOCtl.breakSet : IOCtl.breakClear) == 0 else {
            throw .posix(asserted ? "TIOCSBRK" : "TIOCCBRK")
        }
    }

    func drain() throws(SerialError) {
        while tcdrain(fd) != 0 {
            guard errno == EINTR else { throw .posix("tcdrain") }
        }
    }

    func discard(_ queue: FlushQueue) throws(SerialError) {
        guard tcflush(fd, queue.tcflushQueue) == 0 else { throw .posix("tcflush") }
    }
}

/// Pure termios construction for a set of options, unit-testable without a device.
enum LineSettings {
    /// Rates the Darwin termios speed table carries; anything else goes through IOSSIOSPEED.
    static let standardRates: Set<Int> = [
        50, 75, 110, 134, 150, 200, 300, 600, 1200, 1800, 2400, 4800, 7200, 9600, 14400, 19200, 28800,
        38400, 57600, 76800, 115_200, 230_400,
    ]

    /// Placeholder termios speed while a custom rate is applied right after with IOSSIOSPEED.
    static let customRatePlaceholder = 9600

    static func needsCustomSpeed(_ baudRate: Int) -> Bool { !standardRates.contains(baudRate) }

    static func apply(_ options: SerialOptions, to attributes: inout termios) {
        cfmakeraw(&attributes)

        // PARMRK marks line errors in-band (\377 \0 X; a break is \377 \0 \0) and escapes a data byte
        // 0xFF as \377 \377, which ReceiveDecoder undoes. INPCK is set even without parity: 4.4BSD only
        // escapes 0xFF when INPCK is on, and without the escape \377 \0 \0 in data would read as a break.
        // BRKINT and IGNBRK stay clear so a break is reported instead of flushing input or vanishing.
        var iflag = attributes.c_iflag
        iflag &= ~tcflag_t(IGNBRK | BRKINT | IGNPAR | ISTRIP | INLCR | IGNCR | ICRNL | IXON | IXOFF | IXANY | IMAXBEL)
        iflag |= tcflag_t(PARMRK | INPCK)
        attributes.c_iflag = iflag

        var cflag = attributes.c_cflag
        cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CRTSCTS)
        // HUPCL: the last close drops DTR (and RTS), which the Arduino 1200-baud touch reset depends on. It is
        // the default, but a previous user of the device may have cleared it.
        cflag |= tcflag_t(CREAD | CLOCAL | HUPCL)
        cflag |= tcflag_t(options.dataBits == .seven ? CS7 : CS8)
        if options.stopBits == .two { cflag |= tcflag_t(CSTOPB) }
        switch options.parity {
        case .none: break
        case .even: cflag |= tcflag_t(PARENB)
        case .odd: cflag |= tcflag_t(PARENB | PARODD)
        }
        if options.flowControl == .hardware { cflag |= tcflag_t(CRTSCTS) }
        attributes.c_cflag = cflag

        // VMIN 1 / VTIME 0: with O_NONBLOCK an empty read fails with EAGAIN. VMIN 0 would make it return 0,
        // which is indistinguishable from end of file (device gone).
        withUnsafeMutableBytes(of: &attributes.c_cc) { cc in
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
        }

        let speed = needsCustomSpeed(options.baudRate) ? customRatePlaceholder : options.baudRate
        cfsetspeed(&attributes, speed_t(speed))
    }
}
