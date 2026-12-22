// [BM] blkprobe: finds the data disk (the last virtio block function), writes a pattern across sectors and reads it back through a virtqueue
// (drivers/block/virtio-blk/lib), device addresses from a Stream and completions from the device's interrupt as a Line event. A machine with no
// virtio disk skips it, saying so. It holds only what userboot, its bus manager, handed it (pci(3)), and checks that it can reach nothing else.
import DriverHost
import Node
import Sd
import Sys
import Virtio
import VirtioBlk

/// How a request ended.
final class Answer: @unchecked Sendable {
    var ended = false
    var failure: NodeIPC.NodeError? = nil
}

func run(_ started: Startup) throws(Status) -> UInt64 {
    let handed = DeviceResources.functions
    var chosen: GrantedFunction? = nil
    for f in handed where f.vendor == 0x1af4 && (f.device == 0x1042 || f.device == 0x1001) { chosen = f }
    guard let f = chosen else { Log.write("athanor: blkprobe: skipped, no virtio-blk\n"); return 0 }
    var resources = DeviceResources(f)
    guard resources.confined() else { return 10 }
    Log.write("athanor: blkprobe: handed " + String(handed.count) + " functions: the root lease refused, its windows mint nothing, map nothing past its own pages\n")
    guard let stream = resources.takeBTI() else { return 11 }
    let pci = try PCIDevice(resources)
    let irq = try pci.interrupt(resources)
    guard let notify = pci.notify, let isr = pci.isr else { return 12 }
    let disk = try VirtioDisk(device: pci.device, notify: notify, multiplier: pci.notifyMultiplier, memory: PinnedMemory(bti: stream), vector: irq.vector)
    Log.write("athanor: blkprobe: virtio-blk at " + f.place + ", " + String(disk.sectors) + " sectors\n")
    guard !disk.readOnly, disk.sectors >= 64 else { return 2 }
    let port = try InterruptPort(try irq.handle.duplicate(.inspect | .wait))
    var interrupts = 0
    // A request, its interrupts taken here until it has ended.
    func wait(_ body: (Answer) -> Void) throws(Status) -> Bool {
        let answer = Answer()
        body(answer)
        while !answer.ended {
            _ = try port.wait(deadline: Clock.monotonic() + 30_000_000_000)
            interrupts += 1
            if !irq.msix { _ = isr.read(0, width: 1) }
            try port.ack()
            disk.serviceInterrupt()
        }
        return answer.failure == nil
    }
    let size = 4096
    guard let p = unsafe malloc(size) else { return 3 }
    let buffer = unsafe UnsafeMutableRawBufferPointer(start: p, count: size)
    func transfer(_ op: SdOp, _ sector: UInt64) throws(Status) -> Bool {
        try wait { a in disk.start(op, sector: sector, unsafe SectorBuffer(buffer)) { a.failure = $0; a.ended = true } }
    }
    for round in 0..<3 {
        let sector = disk.sectors / 2 + UInt64(round * 17)            // the middle of the disk: the volume on it is taisced's
        for k in 0..<size { unsafe buffer[k] = UInt8(truncatingIfNeeded: k &* 7 &+ round &* 31 &+ 1) }
        guard try transfer(.write, sector) else { return 13 }
        for k in 0..<size { unsafe buffer[k] = 0 }
        guard try transfer(.read, sector) else { return 14 }
        for k in 0..<size { if unsafe buffer[k] != UInt8(truncatingIfNeeded: k &* 7 &+ round &* 31 &+ 1) { return 4 + UInt64(round) } }
    }
    guard try wait({ a in disk.flush { a.failure = $0; a.ended = true } }) else { return 15 }
    guard interrupts >= 7 else { return 8 }
    var how = " by INTx"
    if case .message(let msix, _, let core) = f.interrupt {                                  // taken on the core the kernel steered it to
        guard try Line.detail(irq.handle).core == core else { return 9 }
        how = (msix ? " by MSI-X on core " : " by MSI on core ") + String(core) + ", as steered"
    }
    Log.write("athanor: blkprobe: wrote and read back 3 runs of 4 KiB through the virtqueue, " + String(interrupts) + " interrupts" + how + "\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
