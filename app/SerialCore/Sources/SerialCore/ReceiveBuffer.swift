import Foundation

/// Undoes PARMRK framing (see LineSettings.apply) across read boundaries, turning in-band error marks into
/// positioned receive errors.
struct ReceiveDecoder {
    enum Event: Equatable {
        case bytes(Data)
        case lineError(SerialError.Kind)
    }

    private enum State { case normal, marker, markerNull }

    /// With parity enabled a marked character is reported as a parity error, otherwise as a framing error.
    /// The tty layer marks both the same way, so this is the best available split.
    let parityEnabled: Bool
    private var state = State.normal

    init(parityEnabled: Bool) {
        self.parityEnabled = parityEnabled
    }

    mutating func reset() { state = .normal }

    mutating func decode(_ input: some Collection<UInt8>) -> [Event] {
        if state == .normal, !input.contains(0xFF) { return input.isEmpty ? [] : [.bytes(Data(input))] }
        var events: [Event] = []
        var run = Data()
        func flush() {
            if !run.isEmpty { events.append(.bytes(run)) }
            run = Data()
        }
        for byte in input {
            switch state {
            case .normal:
                if byte == 0xFF { state = .marker } else { run.append(byte) }
            case .marker:
                switch byte {
                case 0xFF:
                    run.append(0xFF)
                    state = .normal
                case 0x00:
                    state = .markerNull
                default:
                    // Not a sequence the tty layer produces; keep the bytes rather than invent an error.
                    run.append(0xFF)
                    run.append(byte)
                    state = .normal
                }
            case .markerNull:
                flush()
                // The erroneous character itself is dropped, as Chrome does.
                events.append(.lineError(byte == 0 ? .breakReceived : (parityEnabled ? .parity : .framing)))
                state = .normal
            }
        }
        flush()
        return events
    }
}

/// Received bytes and non-fatal receive errors in arrival order, bounded to `capacity` bytes. Bytes are
/// kept contiguous (appends stay in place); errors are marks at the byte position where they occurred.
struct ReceiveBuffer {
    let capacity: Int
    private var bytes = Data()
    /// Errors and the number of bytes buffered ahead of each; offsets are relative to `bytes` start.
    private var marks: [(offset: Int, error: SerialError)] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    var count: Int { bytes.count }
    var isEmpty: Bool { bytes.isEmpty && marks.isEmpty }
    var freeSpace: Int { capacity - bytes.count }

    /// Appends what fits. Bytes that do not fit are dropped and replaced by one BufferOverrunError mark,
    /// so the reader learns exactly where data went missing.
    mutating func append(_ data: Data) {
        let accepted = min(data.count, freeSpace)
        bytes.append(data.prefix(accepted))
        if accepted < data.count {
            if let last = marks.last, last.offset == bytes.count, last.error.kind == .bufferOverrun { return }
            append(SerialError(.bufferOverrun, "receive buffer overflowed; data was lost"))
        }
    }

    mutating func append(_ error: SerialError) {
        marks.append((bytes.count, error))
    }

    /// Takes up to `max` bytes, stopping at the next error; an error at the front is removed and returned.
    /// Nil when empty.
    mutating func take(max: Int) -> Result<Data, SerialError>? {
        if let mark = marks.first, mark.offset == 0 {
            marks.removeFirst()
            return .failure(mark.error)
        }
        guard !bytes.isEmpty else { return nil }
        let n = min(max, marks.first?.offset ?? bytes.count)
        let taken = bytes.prefix(n)
        bytes.removeFirst(n)
        // removeFirst leaves a slice of the old storage; re-base so indices stay zero-based.
        bytes = Data(bytes)
        for i in marks.indices { marks[i].offset -= n }
        return .success(Data(taken))
    }

    mutating func removeAll() {
        bytes = Data()
        marks.removeAll()
    }
}
