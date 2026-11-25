/// Non-fatal receive errors (break, framing, parity, overrun) kept at their byte position in a port's read
/// stream until the reader acknowledges them, so a lost read reply can be re-read and still carries its error
/// (docs/protocol.md, "Receive errors"). Each error gets a 1-based index; the reader acknowledges errors by
/// sending the index of the last one it consumed (`errorsSeen`).
struct ReceiveMarks {
    struct Mark: Equatable {
        /// Stream offset the error sits at: after every byte before it, before every byte after it.
        let offset: Int
        let index: Int
        let error: BridgeError
    }

    private(set) var marks: [Mark] = []
    /// Index of the most recent error; 0 before the first.
    private(set) var lastIndex = 0

    mutating func add(_ error: BridgeError, at offset: Int) {
        lastIndex += 1
        marks.append(Mark(offset: offset, index: lastIndex, error: error))
    }

    /// Forgets every error the reader has consumed.
    mutating func acknowledge(through index: Int) {
        marks.removeAll { $0.index <= index }
    }

    /// Drops every pending error (input discarded); returns the index the reader should continue from.
    mutating func discardAll() -> Int {
        marks.removeAll()
        return lastIndex
    }

    /// The first error the reader has not consumed.
    func next(after errorsSeen: Int) -> Mark? {
        marks.first { $0.index > errorsSeen }
    }
}
