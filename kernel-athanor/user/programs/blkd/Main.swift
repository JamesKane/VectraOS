// [BM] blkd: the block devices (blkd(4)). It owns every virtio block function and serves each as sd(3)'s directory of its tree, `sd0`, `sd1`, ...:
// `data` (the whole device as a file, read and written at byte offsets), `ctl` (geometry and partitions; `flush` makes writes durable, `reread`
// reads the partition table again) and a file for each partition of the GUID table. Programs that need a disk (taisced, disk, fatfs) mount this
// tree at /dev and have no hardware of their own.
import IPC
import Node
import PCI
import Sys
import VirtioBlk
import GPT

/// One virtio block device, started when something first asks about it: an unasked-for disk is never touched.
final class Disk: @unchecked Sendable {
    let lock = Lock()
    static let ioLock = Lock()                                 // one request on the disks at a time: disks on one pin share its line
    var io: Lock { Disk.ioLock }
    let pci: PCIBus
    let function: PCIFunction
    var started: VirtioBlk?
    var failed = false
    init(_ pci: PCIBus, _ f: PCIFunction) { self.pci = pci; function = f }

    var device: VirtioBlk? {
        lock.withLock {
            if started == nil, !failed {
                do throws(Status) { started = try VirtioBlk(bus: pci, function: function) } catch { Log.write("athanor: blkd: a disk would not start: status " + String(error.rawValue) + "\n") }
                failed = started == nil
                if let d = started { Log.write("athanor: blkd: \(d.sectors) sectors started\n") }
            }
            return started
        }
    }

    var size: UInt64 { (device?.sectors ?? 0) * 512 }

    /// The partitions of the disk's table, as files: (name, first byte, bytes). Read when first asked for, and again by `reread`.
    var parts: [(name: String, start: UInt64, bytes: UInt64)]?

    func partitions() -> [(name: String, start: UInt64, bytes: UInt64)] {
        if let p = lock.withLock({ parts }) { return p }
        let found = readTable()
        lock.withLock { parts = found }
        return found
    }

    func rereadTable() { lock.withLock { parts = nil } }

    func readTable() -> [(name: String, start: UInt64, bytes: UInt64)] {
        guard let d = device else { return [] }
        let table = GPT.Table.read(sectorSize: 512, sectors: d.sectors) { sector, count -> [UInt8]? in self.read(sector * 512, count * 512) }
        guard let table else { return [] }
        var out: [(name: String, start: UInt64, bytes: UInt64)] = []
        for e in table.used where e.first <= e.last {
            var name = ""
            for u in e.name.unicodeScalars { name.unicodeScalars.append(u.value < 0x20 || u == " " || u == "/" ? "_" : u) }
            let number = String(e.index + 1)
            var taken = name == "data" || name == "ctl"
            for o in out where NodeIPC.same(o.name, name) { taken = true }
            if name.isEmpty || !NodeIPC.isValidName(name) { name = "part" + number } else if taken { name += number }
            out.append((name, e.first * 512, (e.last - e.first + 1) * 512))
        }
        return out
    }

    /// `count` bytes at `offset`, read as whole sectors.
    func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
        guard let device else { return nil }
        if offset >= size { return [] }
        let n = Int(min(UInt64(count), size - offset))
        let first = offset / 512
        let sectors = Int((offset + UInt64(n) + 511) / 512 - first)
        var out = [UInt8](repeating: 0, count: n)
        var done = 0
        while done < sectors {
            let step = min(sectors - done, 32 * 8)
            var buffer = [UInt8](repeating: 0, count: step * 512)
            var failed = false
            buffer.withUnsafeMutableBytes { p in
                do throws(Status) { io.lock(); defer { io.unlock() }; try device.read(sector: first + UInt64(done), count: step, into: p.baseAddress!) } catch { failed = true }
            }
            if failed { return nil }
            // the part of this step that the caller asked for
            let from = max(offset, (first + UInt64(done)) * 512), to = min(offset + UInt64(n), (first + UInt64(done + step)) * 512)
            if to > from {
                var i = 0
                while i < Int(to - from) { out[Int(from - offset) + i] = buffer[Int(from - (first + UInt64(done)) * 512) + i]; i += 1 }
            }
            done += step
        }
        return out
    }

    /// Whole sectors at a sector's offset; the error for anything else.
    func write(_ offset: UInt64, _ data: [UInt8]) -> NodeError? {
        guard let device else { return .io }
        if device.readOnly { return .denied }
        guard offset % 512 == 0, data.count % 512 == 0, offset + UInt64(data.count) <= size else { return .invalid }
        var done = 0
        while done < data.count {
            let step = min(data.count - done, 32 * 8 * 512)
            var failed = false
            data.withUnsafeBytes { p in
                do throws(Status) { io.lock(); defer { io.unlock() }; try device.write(sector: offset / 512 + UInt64(done / 512), count: step / 512, from: p.baseAddress! + done) } catch { failed = true }
            }
            if failed { return .io }
            done += step
        }
        return nil
    }
}

func run(_ started: inout Started) throws -> UInt64 {
    guard let endpoint = started.take(HandleType.user0) else { return 3 }
    let pci = try PCIBus(lease: Lease.root())
    let tree = Tree()
    let view = tree.makeView()
    var disks: [Disk] = []
    for f in pci.functions where VirtioBlk.isBlock(f) {
        let disk = Disk(pci, f)
        let name = "sd" + String(disks.count)
        disks.append(disk)
        _ = view.directory(name)
        _ = view.device(name + "/data", size: { disk.size }, read: { disk.read($0, $1) }, write: { disk.write($0, $1) })
        _ = view.text(name + "/ctl", read: {
            guard let d = disk.device else { return "" }
            var out = "inquiry virtio-blk\ngeometry \(d.sectors) 512\nalignment 512 0\npart data 0 \(d.sectors)\n"
            for p in disk.partitions() { out += "part \(p.name) \(p.start / 512) \((p.start + p.bytes) / 512)\n" }
            return out
        }, write: { text throws(NodeError) in
            guard let d = disk.device else { throw .io }
            if text.hasPrefix("flush") {
                do throws(Status) { disk.io.lock(); defer { disk.io.unlock() }; try d.flush() } catch { throw .io }
            } else if text.hasPrefix("reread") {
                disk.rereadTable()
            } else { throw .invalid }
        })
        // The partitions are files of the directory, put right whenever it is walked into or listed.
        let shown = Locked("")
        view.refresh(name) { dir in
            let now = disk.partitions()
            var key = ""
            for p in now { key += "\(p.name) \(p.start) \(p.bytes);" }
            if shown.withLock({ let same = $0 == key; $0 = key; return same }) { return }
            var i = 0
            var stale: [TreeNode] = []
            for c in dir.base.children where c.name != "data" && c.name != "ctl" { stale.append(c) }
            for c in stale { dir.remove(c) }
            while i < now.count {
                let p = now[i]
                _ = dir.device(p.name, size: { p.bytes }, read: { disk.read(p.start + $0, Int(min(UInt64($1), $0 < p.bytes ? p.bytes - $0 : 0))) },
                               write: { offset, bytes in offset + UInt64(bytes.count) <= p.bytes ? disk.write(p.start + offset, bytes) : .invalid })
                i += 1
            }
        }
    }
    ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session, node: node) } }
    ipcOnAttach = { session, node in tree.sessionAttached(session, node: node) }
    let service = IPCService(endpoint: endpoint, rootNode: view.base.id)
    var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
    server.connection.deferral = tree.deferral
    ipcAfterServe = { tree.commitWaits() }
    Log.write("athanor: blkd: serving \(disks.count) disks\n")
    try service.serve(&server)
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do {
        var started = try Startup.run(at: startup)
        Process.exit(try run(&started))
    } catch { Log.write("athanor: blkd: FAILED\n"); Process.exit(1) }
}
