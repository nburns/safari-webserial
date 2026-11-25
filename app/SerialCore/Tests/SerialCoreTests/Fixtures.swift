import Darwin
import Foundation
@testable import SerialCore
import TestSupport

/// Stands in for the ioctl layer to check what SerialPort asks of the device.
final class FakeTerminal: TerminalControl, @unchecked Sendable {
    enum Call: Equatable {
        case setAttributes
        case customSpeed(Int)
        case modemBits(Int32, asserted: Bool)
        case setBreak(Bool)
        case drain
        case discard
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private let modemState: Int32

    init(modemState: Int32 = 0) {
        self.modemState = modemState
    }

    var calls: [Call] { lock.withLock { recorded } }

    private func record(_ call: Call) { lock.withLock { recorded.append(call) } }

    func attributes() throws(SerialError) -> termios { termios() }
    func setAttributes(_ attributes: termios) throws(SerialError) { record(.setAttributes) }
    func setCustomSpeed(_ baudRate: Int) throws(SerialError) { record(.customSpeed(baudRate)) }
    func modemBits() throws(SerialError) -> Int32 { modemState }
    func setModemBits(_ bits: Int32, asserted: Bool) throws(SerialError) { record(.modemBits(bits, asserted: asserted)) }
    func setBreak(_ asserted: Bool) throws(SerialError) { record(.setBreak(asserted)) }
    func drain() throws(SerialError) { record(.drain) }
    func discard(_ queue: FlushQueue) throws(SerialError) { record(.discard) }
}

extension SerialPort {
    /// Reads until `count` bytes arrived or `timeout` passed; receive errors propagate.
    func read(exactly count: Int, timeout: Duration = .seconds(5)) async throws -> Data {
        let deadline = ContinuousClock.now + timeout
        var data = Data()
        while data.count < count {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { break }
            if case let .data(chunk) = try await read(maxBytes: count - data.count, timeout: remaining) {
                data.append(chunk)
            }
        }
        return data
    }
}

/// Settings as the kernel holds them, read through a separate, unlocked descriptor.
func kernelAttributes(_ path: String) throws -> termios {
    let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { throw FixtureError("open \(path): \(String(cString: strerror(errno)))") }
    defer { close(fd) }
    var attributes = termios()
    guard tcgetattr(fd, &attributes) == 0 else { throw FixtureError("tcgetattr: \(String(cString: strerror(errno)))") }
    return attributes
}

func speed(of attributes: termios) -> speed_t {
    var attributes = attributes
    return cfgetospeed(&attributes)
}
