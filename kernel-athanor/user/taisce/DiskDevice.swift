// [BM] A virtio disk as Taisce's BlockDevice: 4 KiB blocks over the disk's sectors, in requests of up to 32 pages.
import Sys
import Taisce
import TDCrypto
import VirtioBlk

public struct DiskDevice: BlockDevice {
    public let disk: VirtioBlk
    public let blockSize = 4096
    public var blockCount: UInt64 { disk.sectors / 8 }
    public init(_ disk: VirtioBlk) { self.disk = disk }

    func inRange(_ block: UInt64, _ count: Int) -> Bool { count >= 0 && block <= blockCount && UInt64(count) <= blockCount - block }

    public mutating func read(_ block: UInt64, count: Int) throws(TaisceError) -> [UInt8] {
        guard inRange(block, count) else { throw .outOfRange }
        var out = [UInt8](repeating: 0, count: count * 4096)
        var done = 0
        while done < count {
            let n = min(count - done, 32)
            var failed: Status? = nil
            let d = disk, at = block + UInt64(done), offset = done * 4096
            out.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                do throws(Status) { try d.read(sector: at * 8, count: n * 8, into: p.baseAddress! + offset) } catch { failed = error }
            }
            if let s = failed { throw .io(Int32(s.rawValue)) }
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
            let n = min(count - done, 32)
            var failed: Status? = nil
            let d = disk, at = block + UInt64(done), offset = done * 4096
            bytes.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                do throws(Status) { try d.write(sector: at * 8, count: n * 8, from: p.baseAddress! + offset) } catch { failed = error }
            }
            if let s = failed { throw .io(Int32(s.rawValue)) }
            done += n
        }
    }

    public mutating func flush() throws(TaisceError) {
        do throws(Status) { try disk.flush() } catch { throw .io(Int32(error.rawValue)) }
    }
}
