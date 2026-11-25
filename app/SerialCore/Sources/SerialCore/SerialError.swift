import Darwin

/// Errors from SerialCore. `Kind` raw values are the Web Serial error names (DOMException names, plus
/// `TypeError` for invalid open options), so the bridge maps them 1:1.
public struct SerialError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: String, Sendable, CaseIterable {
        case invalidArgument = "TypeError"
        case notFound = "NotFoundError"
        case invalidState = "InvalidStateError"
        /// Open failure, disconnect, or I/O failure. Fatal: the port stays unusable until closed.
        case network = "NetworkError"
        case notSupported = "NotSupportedError"
        case abort = "AbortError"
        /// Received bytes were dropped because the receive buffer was full. Non-fatal.
        case bufferOverrun = "BufferOverrunError"
        /// A break condition was received. Non-fatal.
        case breakReceived = "BreakError"
        /// A character arrived with a framing error. Non-fatal.
        case framing = "FramingError"
        /// A character arrived with a parity error. Non-fatal.
        case parity = "ParityError"
        case unknown = "UnknownError"
    }

    public let kind: Kind
    public let message: String
    /// The errno behind the failure, when it came from a system call.
    public let posixCode: Int32?

    public init(_ kind: Kind, _ message: String, posixCode: Int32? = nil) {
        self.kind = kind
        self.message = message
        self.posixCode = posixCode
    }

    /// Receive errors a reader can continue past (Web Serial re-creates the readable stream after them).
    public var isNonFatalReceiveError: Bool {
        switch kind {
        case .bufferOverrun, .breakReceived, .framing, .parity: true
        default: false
        }
    }

    public var description: String { "\(kind.rawValue): \(message)" }

    /// Maps a failed system call. Web Serial reports any OS failure to open, configure or signal a port as
    /// NetworkError; a missing device is NotFoundError. `posixCode` keeps the detail.
    static func posix(_ operation: String, _ code: Int32 = errno) -> SerialError {
        SerialError(code == ENOENT ? .notFound : .network, "\(operation): \(String(cString: strerror(code)))", posixCode: code)
    }
}
