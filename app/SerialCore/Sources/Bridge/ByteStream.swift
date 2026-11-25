import Foundation

/// Bytes addressed by absolute stream offset, retained until the reader acknowledges them. Offsets make
/// resent writes and re-pulled reads idempotent (docs/protocol.md, "Streams").
struct ByteStream {
    let capacity: Int
    /// Offset of the first retained byte; everything before it was acknowledged by a read.
    private(set) var base = 0
    private(set) var buffer = Data()

    init(capacity: Int) {
        self.capacity = capacity
    }

    /// Offset the next new byte will get.
    var end: Int { base + buffer.count }
    var credit: Int { capacity - buffer.count }

    /// Appends the part of `data` (which starts at `offset`) not already received, up to the free space.
    /// Returns how many new bytes were accepted.
    mutating func write(offset: Int, data: Data) throws(BridgeError) -> Int {
        guard offset <= end else {
            throw BridgeError(.invalidStateError, "write at \(offset) skips past stream end \(end)")
        }
        let duplicate = end - offset
        guard duplicate < data.count else { return 0 }
        let fresh = data.dropFirst(duplicate)
        let accepted = min(fresh.count, credit)
        buffer.append(fresh.prefix(accepted))
        return accepted
    }

    /// Releases every byte before `offset`. Returns false if `offset` is behind an earlier acknowledgement
    /// (a superseded, stale pull).
    mutating func acknowledge(through offset: Int) throws(BridgeError) -> Bool {
        guard offset <= end else {
            throw BridgeError(.invalidStateError, "read at \(offset) is past stream end \(end)")
        }
        guard offset >= base else { return false }
        buffer.removeFirst(offset - base)
        base = offset
        // removeFirst keeps a slice of the old storage; re-base so indices stay zero-based.
        buffer = Data(buffer)
        return true
    }

    func available(from offset: Int) -> Int { offset >= base ? end - offset : 0 }

    func read(from offset: Int, max: Int) -> Data {
        guard offset >= base else { return Data() }
        let start = offset - base
        return buffer.subdata(in: start..<(start + min(max, end - offset)))
    }
}
