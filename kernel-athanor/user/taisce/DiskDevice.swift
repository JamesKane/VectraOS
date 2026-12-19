// [BM] A disk as Taisce's BlockDevice: 4 KiB blocks over a byte-addressed device that the owner of the transport (blkd's `data` file) reads and
// writes in pieces of at most 32 KiB. The transport is given as closures, so this file knows no hardware and no IPC.
import Sys
import Taisce
import TDCrypto

public final class BlockLink: @unchecked Sendable {
    public let bytes: UInt64
    public let read: (UInt64, Int) -> [UInt8]?
    public let write: (UInt64, [UInt8]) -> Bool
    public let flush: () -> Bool
    public init(bytes: UInt64, read: @escaping (UInt64, Int) -> [UInt8]?, write: @escaping (UInt64, [UInt8]) -> Bool, flush: @escaping () -> Bool) {
        self.bytes = bytes; self.read = read; self.write = write; self.flush = flush
    }
}

public struct DiskDevice: BlockDevice {
    public let link: BlockLink
    public let blockSize = 4096
    public var blockCount: UInt64 { link.bytes / 4096 }
    public init(_ link: BlockLink) { self.link = link }

    static let piece = 8                                          // blocks a call moves: 32 KiB

    func inRange(_ block: UInt64, _ count: Int) -> Bool { count >= 0 && block <= blockCount && UInt64(count) <= blockCount - block }

    public mutating func read(_ block: UInt64, count: Int) throws(TaisceError) -> [UInt8] {
        guard inRange(block, count) else { throw .outOfRange }
        var out: [UInt8] = []
        out.reserveCapacity(count * 4096)
        var done = 0
        while done < count {
            let n = min(count - done, Self.piece)
            guard let part = link.read((block + UInt64(done)) * 4096, n * 4096), part.count == n * 4096 else { throw .io(-1) }
            out += part
            done += n
        }
        return out
    }

    public mutating func write(_ block: UInt64, _ bytes: [UInt8]) throws(TaisceError) {
        guard bytes.count % 4096 == 0 else { throw .outOfRange }
        let count = bytes.count / 4096
        guard inRange(block, count) else { throw .outOfRange }
        var done = 0
        while done < count {
            let n = min(count - done, Self.piece)
            guard link.write((block + UInt64(done)) * 4096, Array(bytes[(done * 4096)..<((done + n) * 4096)])) else { throw .io(-1) }
            done += n
        }
    }

    public mutating func flush() throws(TaisceError) {
        guard link.flush() else { throw .io(-1) }
    }
}
