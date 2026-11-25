/// Line settings for `SerialPort.open`, mirroring Web Serial's `SerialOptions`. `bufferSize` is not here:
/// it sizes the page-side streams; the app's buffers are transport buffers (`SerialPort.Configuration`).
public struct SerialOptions: Sendable, Equatable {
    public enum DataBits: Int, Sendable { case seven = 7, eight = 8 }
    public enum StopBits: Int, Sendable { case one = 1, two = 2 }
    public enum Parity: String, Sendable { case none, even, odd }
    public enum FlowControl: String, Sendable { case none, hardware }

    public var baudRate: Int
    public var dataBits: DataBits
    public var stopBits: StopBits
    public var parity: Parity
    public var flowControl: FlowControl

    public init(
        baudRate: Int,
        dataBits: DataBits = .eight,
        stopBits: StopBits = .one,
        parity: Parity = .none,
        flowControl: FlowControl = .none
    ) {
        self.baudRate = baudRate
        self.dataBits = dataBits
        self.stopBits = stopBits
        self.parity = parity
        self.flowControl = flowControl
    }

    func validate() throws(SerialError) {
        // termios and IOSSIOSPEED carry the rate as an unsigned long; the spec requires a positive rate.
        guard baudRate > 0, baudRate <= Int(UInt32.max) else {
            throw SerialError(.invalidArgument, "baudRate must be a positive integer, got \(baudRate)")
        }
    }
}

/// Web Serial `SerialOutputSignals`: nil leaves a signal unchanged.
public struct OutputSignals: Sendable, Equatable {
    public var dataTerminalReady: Bool?
    public var requestToSend: Bool?
    public var `break`: Bool?

    public init(dataTerminalReady: Bool? = nil, requestToSend: Bool? = nil, break: Bool? = nil) {
        self.dataTerminalReady = dataTerminalReady
        self.requestToSend = requestToSend
        self.break = `break`
    }
}

/// Web Serial `SerialInputSignals`.
public struct InputSignals: Sendable, Equatable {
    public var dataCarrierDetect: Bool
    public var clearToSend: Bool
    public var ringIndicator: Bool
    public var dataSetReady: Bool

    public init(dataCarrierDetect: Bool, clearToSend: Bool, ringIndicator: Bool, dataSetReady: Bool) {
        self.dataCarrierDetect = dataCarrierDetect
        self.clearToSend = clearToSend
        self.ringIndicator = ringIndicator
        self.dataSetReady = dataSetReady
    }
}
