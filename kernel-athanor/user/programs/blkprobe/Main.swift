// [BM] blkprobe: finds the data disk (the last virtio block function), writes a pattern across sectors and reads it back through a virtqueue,
// device addresses from a Stream and completions from the device's interrupt as a Line event. A machine with no virtio disk skips it, saying so.
// It holds only what userboot, its bus manager, handed it (pci(3)), and checks that it can reach nothing else.
import PCI
import Sys
import VirtioBlk

func run(_ started: inout Started) throws(Status) -> UInt64 {
    let pci = try PCIBus(granted: &started)
    var chosen: PCIFunction? = nil
    for f in pci.functions where VirtioBlk.isBlock(f) { chosen = f }
    guard let f = chosen else { Log.write("athanor: blkprobe: skipped, no virtio-blk\n"); return 0 }
    guard pci.confined(f) else { return 10 }
    Log.write("athanor: blkprobe: handed " + String(pci.functions.count) + " functions: the root lease refused, its windows mint nothing, map nothing past its own pages\n")
    let disk = try VirtioBlk(bus: pci, function: f)
    Log.write("athanor: blkprobe: virtio-blk at " + f.place + ", " + String(disk.sectors) + " sectors\n")
    guard !disk.readOnly, disk.sectors >= 64 else { return 2 }
    let page = try Memory.create(pages: 1, eager: true)
    let at = try Memory.map(page, length: 4096, Prot.read | Prot.write)
    guard let p = unsafe UnsafeMutableRawPointer(bitPattern: UInt(at)) else { return 3 }
    var round: UInt64 = 0
    while round < 3 {
        let sector: UInt64 = disk.sectors / 2 + round * 17            // the middle of the disk: the volume on it is taisced's
        var k: UInt64 = 0
        while k < 4096 { store8(at + k, (k &* 7 &+ round &* 31 &+ 1) & 0xff); k += 1 }
        try disk.write(sector: sector, count: 8, from: p)
        k = 0
        while k < 4096 { store8(at + k, 0); k += 1 }
        try disk.read(sector: sector, count: 8, into: p)
        k = 0
        while k < 4096 { if load8(at + k) != (k &* 7 &+ round &* 31 &+ 1) & 0xff { return 4 + round }; k += 1 }
        round += 1
    }
    try disk.flush()
    guard disk.interrupts >= 7 else { return 8 }
    var how = " by INTx"
    if disk.message {                                                                        // MSI-X: taken on the core the kernel steered it to
        guard disk.lastCore == disk.steeredCore else { return 9 }
        how = " by MSI-X on core " + String(disk.steeredCore) + ", as steered"
    }
    Log.write("athanor: blkprobe: wrote and read back 3 runs of 4 KiB through the virtqueue, " + String(disk.interrupts) + " interrupts" + how + "\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
