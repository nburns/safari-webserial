import Darwin
import Foundation
@testable import SerialCore

/// Two connected pseudo-terminals from `socat pty,rawer,link=A pty,rawer,link=B`: bytes written to one
/// arrive at the other, so each end behaves like a serial port with a null-modem cable. PTYs carry no
/// modem lines and reject IOSSIOSPEED; tests for those degrade (see PortTests) and the hardware suite
/// covers them.
final class PTYPair: @unchecked Sendable {
    static let socatPath: String? = {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let candidates = path.split(separator: ":").map { "\($0)/socat" } + ["/opt/homebrew/bin/socat", "/usr/local/bin/socat"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    static var isAvailable: Bool { socatPath != nil }

    /// Symlinks to the PTY devices, which is what the ports open.
    let first: String
    let second: String
    private let directory: URL
    private var pid: pid_t = 0
    private var holders: [Int32] = []

    init() throws {
        guard let socat = Self.socatPath else { throw FixtureError("socat not installed (brew install socat)") }
        directory = FileManager.default.temporaryDirectory.appending(path: "webserial-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        first = directory.appending(path: "a").path
        second = directory.appending(path: "b").path

        let arguments = [socat, "pty,rawer,link=\(first)", "pty,rawer,link=\(second)"]
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        var argv = arguments.map { strdup($0) } + [nil]
        defer { for arg in argv { free(arg) } }
        let status = posix_spawn(&pid, socat, &actions, nil, &argv, environ)
        guard status == 0 else { throw FixtureError("posix_spawn socat: \(String(cString: strerror(status)))") }

        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: first) || !FileManager.default.fileExists(atPath: second) {
            guard ContinuousClock.now < deadline else {
                disconnect()
                throw FixtureError("socat did not create its PTYs")
            }
            usleep(10_000)
        }
        // socat exits when the last descriptor on either PTY closes. Holding one (unlocked, never read) lets
        // a test close a port and reopen the same device.
        for path in [first, second] {
            let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
            guard fd >= 0 else {
                disconnect()
                throw FixtureError("open \(path): \(String(cString: strerror(errno)))")
            }
            holders.append(fd)
        }
    }

    /// Ends socat, which hangs up both PTYs: the ports see a disconnect.
    func disconnect() {
        guard pid > 0 else { return }
        // SIGKILL: the test runner may hand children a signal mask that blocks SIGTERM.
        kill(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        pid = 0
    }

    deinit {
        disconnect()
        for fd in holders { close(fd) }
        try? FileManager.default.removeItem(at: directory)
    }
}

struct FixtureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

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
