// [BM] A disk as Taisce's BlockDevice: 4 KiB blocks over a byte-addressed device (a file of sd(3)'s). The transport is given as closures, so
// this file knows no hardware and no IPC.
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

    func inRange(_ block: UInt64, _ count: Int) -> Bool { count >= 0 && block <= blockCount && UInt64(count) <= blockCount - block }

    public mutating func read(_ block: UInt64, count: Int) throws(TaisceError) -> [UInt8] {
        guard inRange(block, count) else { throw .outOfRange }
        guard let out = link.read(block * 4096, count * 4096), out.count == count * 4096 else { throw .io(-1) }
        return out
    }

    public mutating func write(_ block: UInt64, _ bytes: [UInt8]) throws(TaisceError) {
        guard bytes.count % 4096 == 0, inRange(block, bytes.count / 4096) else { throw .outOfRange }
        guard link.write(block * 4096, bytes) else { throw .io(-1) }
    }

    public mutating func flush() throws(TaisceError) {
        guard link.flush() else { throw .io(-1) }
    }
}
