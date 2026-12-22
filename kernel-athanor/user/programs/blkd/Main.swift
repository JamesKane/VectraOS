// [BM] blkd: the block devices (blkd(4)). It owns every virtio block function and NVMe controller the launcher hands it (pci(3); the virtio
// disks first, each in the bus's order) and serves each as sd(3)'s directory of its tree, `sd0`, `sd1`, ...:
// `data` (the whole device as a file, read and written at byte offsets), `ctl` (geometry and partitions; `flush` makes writes durable, `reread`
// reads the partition table again) and a file for each partition of the GUID table. Programs that need a disk (taisced, disk, fatfs) mount this
// tree at /dev and have no hardware of their own.
import DriverHost
import IPC
import Node
import NvmeController
import Sd
import Sys
import Virtio
import VirtioBlk

/// One disk, started when something first asks about it: an unasked-for disk is never touched.
final class Unit: @unchecked Sendable {
    let lock = Lock()
    let function: GrantedFunction
    /// The function's handles, taken at the start: a pin's Line comes with the first function on it, whichever disk is asked for first.
    var resources: DeviceResources
    let deadline: SdDeadline
    var started: Disk? = nil
    var failed = false
    /// What ctl's `inquiry` says.
    var inquiry = ""
    /// The partitions of the disk's table. Read when first asked for, and again by `reread`.
    var parts: [SdPartition]? = nil

    init(_ f: GrantedFunction, _ deadline: SdDeadline) { function = f; resources = DeviceResources(f); self.deadline = deadline }

    static func isVirtio(_ f: GrantedFunction) -> Bool { f.vendor == 0x1af4 && (f.device == 0x1042 || f.device == 0x1001) }
    static func isNvme(_ f: GrantedFunction) -> Bool { f.classCode == 0x01_08_02 }

    var device: Disk? {
        lock.withLock {
            if started == nil, !failed {
                do throws(Status) { started = deadline.watched(try Self.isNvme(function) ? nvme() : virtio()) } catch {
                    Log.write("athanor: blkd: a disk would not start: status " + String(error.rawValue) + "\n")
                }
                failed = started == nil
                if let d = started { Log.write("athanor: blkd: \(d.capacity) sectors started" + (d.readOnly ? ", read only\n" : "\n")) }
            }
            return started
        }
    }

    /// The virtio block device's driver, its interrupt served on a thread of its own.
    func virtio() throws(Status) -> Disk {
        guard let stream = resources.takeBTI() else { throw .notFound }
        let pci = try PCIDevice(resources)
        let irq = try pci.interrupt(resources)
        guard let notify = pci.notify, let isr = pci.isr else { throw .notSupported }
        let disk = try VirtioDisk(device: pci.device, notify: notify, multiplier: pci.notifyMultiplier, memory: PinnedMemory(bti: stream), vector: irq.vector)
        let message = irq.msix
        _ = try InterruptThread(irq.handle, lossy: !message) { _, ack in
            if !message { _ = isr.read(0, width: 1) }                                       // the pin's line goes down
            ack()
            disk.serviceInterrupt()
        }
        inquiry = "virtio-blk"
        return disk
    }

    /// The NVMe controller's first namespace. A machine's disks hold other systems: only QEMU's scratch disk is written, told by its vendor
    /// (the function's and Identify's) and its serial number.
    func nvme() throws(Status) -> Disk {
        guard let stream = resources.takeBTI() else { throw .notFound }
        let config = try resources.mapConfig()
        config.store16(4, config.load16(4) | 6)                                             // memory space, bus master
        if let pcie = pciCapability(config, 0x10) { config.store16(pcie + 8, config.load16(pcie + 8) & ~0x10) }  // relaxed ordering off
        let irq = try PCIInterrupt(resources, config: config)
        let vendor = function.vendor
        let disk = try NvmeDisk(MappedRegisters(try resources.map(bar: 0)), memory: PinnedMemory(bti: stream),
                                writable: { vendor == 0x1b36 && $0.vendor == 0x1b36 && NodeIPC.same($0.serial, "athanor-scratch") })
        _ = try InterruptThread(irq.handle, lossy: !irq.msix) { _, ack in
            ack()                                                                             // before the queue is read: what is posted meanwhile interrupts again
            disk.serviceInterrupt()
        }
        inquiry = "nvme " + disk.model
        return disk
    }

    var size: UInt64 { device.map { $0.capacity * UInt64($0.sectorSize) } ?? 0 }

    func partitions() -> [SdPartition] {
        if let p = lock.withLock({ parts }) { return p }
        let found = device.flatMap { GPT.partitions($0) } ?? []
        lock.withLock { parts = found }
        return found
    }

    func rereadTable() { lock.withLock { parts = nil } }

    /// `count` bytes at `offset`, read as whole sectors.
    func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
        guard let device else { return nil }
        if offset >= size { return [] }
        let n = Int(min(UInt64(count), size - offset)), ss = UInt64(device.sectorSize)
        guard n > 0 else { return [] }
        let first = offset / ss, last = (offset + UInt64(n) + ss - 1) / ss
        var sectors = [UInt8](repeating: 0, count: Int((last - first) * ss))
        let failure = unsafe sectors.withUnsafeMutableBytes { b in DiskRequest.transfer(device, .read, sector: first, unsafe SectorBuffer(b)) }
        guard failure == nil else { return nil }
        let skip = Int(offset - first * ss)
        return skip == 0 && n == sectors.count ? sectors : Array(sectors[skip..<skip + n])
    }

    /// Whole sectors at a sector's offset; the error for anything else.
    func write(_ offset: UInt64, _ data: [UInt8]) -> NodeError? {
        guard let device else { return .io }
        if device.readOnly { return .denied }
        let ss = UInt64(device.sectorSize)
        guard offset % ss == 0, UInt64(data.count) % ss == 0, offset <= size, UInt64(data.count) <= size - offset else { return .invalid }
        var bytes = data
        let failure = unsafe bytes.withUnsafeMutableBytes { b in DiskRequest.transfer(device, .write, sector: offset / ss, unsafe SectorBuffer(b)) }
        return failure == nil ? nil : .io
    }
}

func run(_ started: Startup) throws -> UInt64 {
    guard let endpoint = started.take(HandleType.user0) else { return 3 }
    let tree = Tree()
    let view = tree.makeView()
    var disks: [Unit] = []
    var found: [GrantedFunction] = []                                                      // what the launcher handed it (pci(3))
    for f in DeviceResources.functions where Unit.isVirtio(f) { found.append(f) }
    for f in DeviceResources.functions where Unit.isNvme(f) { found.append(f) }
    let deadline = SdDeadline()
    for f in found {
        let disk = Unit(f, deadline)
        let name = "sd" + String(disks.count)
        disks.append(disk)
        _ = view.directory(name)
        _ = view.device(name + "/data", size: { disk.size }, read: { disk.read($0, $1) }, write: { disk.write($0, $1) })
        _ = view.text(name + "/ctl", read: {
            guard let d = disk.device else { return "" }
            var out = "inquiry " + disk.inquiry + "\ngeometry \(d.capacity) \(d.sectorSize)\nalignment \(d.sectorSize) 0\npart data 0 \(d.capacity)\n"
            for p in disk.partitions() { out += "part \(p.name) \(p.start) \(p.end)\n" }
            out += d.readOnly ? "readonly 1\n" : "readonly 0\n"
            return out
        }, write: { text throws(NodeError) in
            guard let d = disk.device else { throw .io }
            if text.hasPrefix("flush") {
                if DiskRequest.flush(d) != nil { throw .io }
            } else if text.hasPrefix("reread") {
                disk.rereadTable()
            } else { throw .invalid }
        })
        // The partitions are files of the directory, put right whenever it is walked into or listed.
        let shown = Locked("")
        view.refresh(name) { dir in
            let now = disk.partitions()
            var key = ""
            for p in now { key += "\(p.name) \(p.start) \(p.end);" }
            if shown.withLock({ let same = $0 == key; $0 = key; return same }) { return }
            var i = 0
            var stale: [TreeNode] = []
            for c in dir.base.children where c.name != "data" && c.name != "ctl" { stale.append(c) }
            for c in stale { dir.remove(c) }
            while i < now.count {
                let p = now[i]
                let ss = UInt64(disk.device?.sectorSize ?? 512), start = p.start * ss, bytes = (p.end - p.start) * ss
                _ = dir.device(p.name, size: { bytes }, read: { disk.read(start + $0, Int(min(UInt64($1), $0 < bytes ? bytes - $0 : 0))) },
                               write: { offset, data in
                                   offset <= bytes && UInt64(data.count) <= bytes - offset ? disk.write(start + offset, data) : .invalid
                               })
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
        let started = try Startup.run(at: startup)
        Process.exit(code: try run(started))
    } catch { Log.write("athanor: blkd: FAILED\n"); Process.exit(code: 1) }
}
