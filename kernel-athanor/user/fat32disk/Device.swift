// [BM] (module Fat32Disk, shared by fatfs and install) A disk's partition as a FAT32 device: Fat32's `FatDevice` over blkd's partition file, in whole sectors, flushed through its disk's `ctl`.
import Fat32
import IPC
import Node
import Sys

public struct NodeFatDevice: FatDevice {
    /// The most bytes one batch moves: a message holds 64 KiB, with the operations' headers.
    public static let batchBytes = 61440

    public final class Channels: @unchecked Sendable {
        var data: NodeIPC.NodeClient
        var ctl: NodeIPC.NodeClient
        public init(data: consuming NodeIPC.NodeClient, ctl: consuming NodeIPC.NodeClient) {
            self.data = data
            self.ctl = ctl
        }
    }

    let channels: Channels
    public let sectorSize: Int
    public let byteCount: UInt64

    public init(data: consuming NodeIPC.NodeClient, ctl: consuming NodeIPC.NodeClient, sectorSize: Int) throws(FatError) {
        var d = data
        do throws(NodeIPC.NodeClient.Failure) { byteCount = try d.stat(fields: NodeIPC.Fields.size).size } catch { throw .io }
        channels = Channels(data: d, ctl: ctl)
        self.sectorSize = sectorSize
    }

    public mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        var at = offset
        var left = count
        while left > 0 {
            var ops: [NodeIPC.Op] = []
            var sizes: [Int] = []
            var a = at, l = left, batched = 0
            while l > 0, ops.count < NodeIPC.maxOps, batched < Self.batchBytes {
                let n = min(l, NodeIPC.maxIO, Self.batchBytes - batched)
                ops.append(.read(offset: a, max: UInt32(n)))
                sizes.append(n)
                a += UInt64(n)
                l -= n
                batched += n
            }
            let results: [NodeIPC.Outcome]
            do throws(NodeIPC.NodeClient.Failure) { results = try channels.data.run(ops).results } catch { throw .io }
            var i = 0
            while i < results.count {
                guard case .data(let d) = results[i], d.count == sizes[i] else { throw .io }
                out += d
                i += 1
            }
            at = a
            left = l
        }
        return out
    }

    public mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
        var done = 0
        while done < bytes.count {
            var ops: [NodeIPC.Op] = []
            var sizes: [Int] = []
            var d = done, batched = 0
            while d < bytes.count, ops.count < NodeIPC.maxOps, batched < Self.batchBytes {
                let n = min(bytes.count - d, NodeIPC.maxIO, Self.batchBytes - batched)
                ops.append(.write(offset: offset + UInt64(d), data: Array(bytes[d..<(d + n)])))
                sizes.append(n)
                d += n
                batched += n
            }
            let results: [NodeIPC.Outcome]
            do throws(NodeIPC.NodeClient.Failure) { results = try channels.data.run(ops).results } catch { throw .io }
            var i = 0
            while i < results.count {
                guard case .wrote(let w) = results[i], Int(w) == sizes[i] else { throw .io }
                i += 1
            }
            done = d
        }
    }

    public mutating func flush() throws(FatError) {
        do throws(NodeIPC.NodeClient.Failure) { _ = try channels.ctl.write(offset: 0, Array("flush".utf8)) } catch { throw .io }
    }
}
