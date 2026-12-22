// [BM] (module Fat32Disk, shared by fatfs and install) A disk's partition as a FAT32 device: Fat32's `FatDevice` over a file of sd(3)'s
// (`SdFile`), in whole sectors.
import Fat32
import Node
import Sd
import Sys

public struct NodeFatDevice: FatDevice {
    let file: SdFile
    public var sectorSize: Int { file.sectorSize }
    public var byteCount: UInt64 { file.size }
    /// The disk is not to be written.
    public var readOnly: Bool { file.readOnly }

    public init(_ path: String, in ns: Namespace) throws(NamespaceError) { file = try SdFile(path, in: ns) }

    public mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
        do throws(NodeIPC.NodeError) {
            let out = try file.read(at: offset, count: count)
            if out.count == count { return out }
        } catch {}
        throw .io
    }

    public mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
        do throws(NodeIPC.NodeError) { try file.write(at: offset, bytes) } catch { throw error == .denied ? .readOnly : .io }
    }

    public mutating func flush() throws(FatError) {
        do throws(NodeIPC.NodeError) { try file.flush() } catch { throw .io }
    }
}
