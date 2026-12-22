// [BM] nvmeprobe: every NVMe controller on the PCI bus (drivers/block/nvme/lib): its identity and namespace, LBA 0 and the GPT header read
// through its I/O queue, and on QEMU's scratch disk a pattern written and read back. It holds only the controllers userboot, its bus manager,
// handed it (pci(3)). A machine with no NVMe controller skips it, saying so.
// On QEMU a failure ends it with a code; on other hardware it says FAILED and ends with 0, so the boot goes on to its reboot.
import DriverHost
import Node
import NvmeController
import Sd
import Sys

/// How a request ended.
final class Answer: @unchecked Sendable {
    var ended = false
    var failure: NodeIPC.NodeError? = nil
}

/// A controller driven from this one thread: each request's interrupt waited for here, and the queue looked at when none comes.
final class Probed {
    let place: String
    let interrupt: GrantedFunction.Interrupt
    let config: Registers
    let irq: PCIInterrupt?
    let port: InterruptPort?
    let disk: NvmeDisk<MappedRegisters>
    var interrupts = 0
    /// Requests found ended by looking, after a wait for the interrupt ran out.
    var missed = 0

    init(_ f: GrantedFunction) throws(Status) {
        var resources = DeviceResources(f)
        place = f.place
        interrupt = f.interrupt
        guard let stream = resources.takeBTI() else { throw .notFound }
        config = try resources.mapConfig()
        config.store16(4, config.load16(4) | 6)                                                // memory space, bus master
        if let pcie = pciCapability(config, 0x10) { config.store16(pcie + 8, config.load16(pcie + 8) & ~0x10) }     // relaxed ordering off
        var irq: PCIInterrupt? = nil, port: InterruptPort? = nil
        if resources.hasMSI {
            let made = try PCIInterrupt(resources, config: config)
            port = try InterruptPort(try made.handle.duplicate(.inspect | .wait))
            irq = made
        }
        self.irq = irq
        self.port = port
        let vendor = f.vendor
        // A board's disks hold other systems: only QEMU's scratch disk is written.
        disk = try NvmeDisk(MappedRegisters(try resources.map(bar: 0)), memory: PinnedMemory(bti: stream),
                            writable: { isScratchDisk($0, function: vendor) })
        try? self.port?.ack()                                                                  // what the admin queue's completions raised
    }

    /// A request begun by `body`, waited for; whether it succeeded.
    func wait(_ body: (Answer) -> Void) throws(Status) -> NodeIPC.NodeError? {
        let answer = Answer()
        body(answer)
        let end = Clock.monotonic() + 10_000_000_000
        while !answer.ended {
            var came = false
            if port != nil {
                do throws(Status) {
                    _ = try port!.wait(deadline: end)
                    try port!.ack()                                                            // taken back before the queue is read
                    interrupts += 1
                    came = true
                } catch { guard error == .timedOut else { throw error } }
            }
            disk.serviceInterrupt()
            if !came, Clock.monotonic() >= end {
                guard answer.ended else { throw .timedOut }
                if port != nil { missed += 1 }
            }
        }
        return answer.failure
    }

    func transfer(_ op: SdOp, _ sector: UInt64, _ bytes: UnsafeMutableRawBufferPointer) throws(Status) -> NodeIPC.NodeError? {
        try wait { a in disk.start(op, sector: sector, unsafe SectorBuffer(bytes)) { a.failure = $0; a.ended = true } }
    }

    /// The controller shut down and its bus mastering off: it reaches no memory of ours.
    func shutDown() {
        disk.shutDown()
        config.store16(4, config.load16(4) & ~4)
    }
}

/// Whether the controller is QEMU's test disk, the one NVMe disk anything here writes: its vendor, on the function and in Identify, and its
/// serial number.
func isScratchDisk(_ id: NvmeIdentity, function vendor: UInt16) -> Bool {
    vendor == 0x1b36 && id.vendor == 0x1b36 && Framebuffer.same(id.serial, "athanor-scratch")
}

/// One controller: identity, namespace, LBA 0, the GPT header, and the scratch disk's writes. nil when it all held, else why.
func probe(_ f: GrantedFunction) -> String? {
    let at = "athanor: nvmeprobe: " + f.place
    let c: Probed
    do throws(Status) { c = try Probed(f) } catch { return "would not start: status " + String(error.rawValue) }
    defer { c.shutDown() }
    let d = c.disk, id = d.identity
    Log.write(at + ": " + id.model + ", serial " + id.serial + ", firmware " + id.firmware + ", NVMe " + String(id.version >> 16) + "."
              + String(id.version >> 8 & 0xff) + "\n")
    Log.write(at + ": namespace " + String(d.namespace) + ", " + String(d.sectors) + " sectors of " + String(d.sectorSize) + " bytes, "
              + (d.readOnly ? "read only" : "writable (the scratch disk)") + "\n")
    guard id.vendor == f.vendor else { return "Identify's vendor id is not the function's: the controller's DMA did not reach memory" }
    let size = 32768
    guard let p = unsafe malloc(size) else { return "no memory" }
    defer { unsafe free(p) }
    let sector = unsafe UnsafeMutableRawBufferPointer(start: p, count: d.sectorSize)
    do throws(Status) {
        guard try c.transfer(.read, 0, sector) == nil else { return "LBA 0 would not read" }
        let mbr = unsafe sector[510] == 0x55 && sector[511] == 0xaa
        guard try c.transfer(.read, 1, sector) == nil else { return "LBA 1 would not read" }
        var gpt = true
        let sig: [UInt8] = [0x45, 0x46, 0x49, 0x20, 0x50, 0x41, 0x52, 0x54]                         // "EFI PART"
        for i in 0..<8 where unsafe sector[i] != sig[i] { gpt = false }
        let entries = unsafe p.loadUnaligned(fromByteOffset: 80, as: UInt32.self)
        Log.write(at + ": LBA 0 " + (mbr ? "has the boot signature" : "has no boot signature") + "; LBA 1 "
                  + (gpt ? "is a GPT header (EFI PART), " + String(entries) + " entries" : "is no GPT header") + "\n")
        if !d.readOnly {
            let bytes = unsafe UnsafeMutableRawBufferPointer(start: p, count: size)
            for round in 0..<3 {
                let first = d.sectors / 2 + UInt64(round * 17)
                for k in 0..<size { unsafe bytes[k] = UInt8(truncatingIfNeeded: k &* 7 &+ round &* 31 &+ 1) }
                guard try c.transfer(.write, first, bytes) == nil else { return "a write failed" }
                for k in 0..<size { unsafe bytes[k] = 0 }
                guard try c.transfer(.read, first, bytes) == nil else { return "a read failed" }
                for k in 0..<size { if unsafe bytes[k] != UInt8(truncatingIfNeeded: k &* 7 &+ round &* 31 &+ 1) { return "read back differs" } }
            }
            guard try c.wait({ a in d.flush { a.failure = $0; a.ended = true } }) == nil else { return "a flush failed" }
            Log.write(at + ": wrote and read back 3 runs of " + String(size / 1024) + " KiB\n")
        } else {
            // A write to a read-only disk is refused in this program, before the controller sees it.
            guard try c.transfer(.write, 0, sector) == .denied else { return "a write to a read-only disk was not refused" }
        }
    } catch { return "I/O failed: status " + String(error.rawValue) }
    var how = "polled"
    switch c.interrupt {
    case .message(let msix, _, let core):
        how = (msix ? "by MSI-X on core " : "by MSI on core ") + String(core)
        if c.missed > 0 { how += ", " + String(c.missed) + " found by polling after the interrupt never came" }
    case .wired(_, let refusal): if refusal != 0 { how = "polled (no message line: status " + String(refusal) + ")" }
    case .none: break
    }
    Log.write(at + ": " + String(d.requests) + " I/O commands, " + String(c.interrupts) + " interrupts, " + how + "\n")
    return c.missed > 0 ? "interrupts were lost" : nil
}

func run(_ started: Startup) throws(Status) -> UInt64 {
    var found: [GrantedFunction] = []
    for f in DeviceResources.functions where f.classCode == 0x01_08_02 { found.append(f) }
    guard !found.isEmpty else { Log.write("athanor: nvmeprobe: skipped, no nvme\n"); return 0 }
    var failed = 0
    var qemu = false
    for f in found {
        if f.vendor == 0x1b36 { qemu = true }
        Log.write("athanor: nvmeprobe: nvme at " + f.place + ", " + String(f.vendor, radix: 16) + ":" + String(f.device, radix: 16) + "\n")
        if let why = probe(f) { Log.write("athanor: nvmeprobe: " + f.place + ": FAILED: " + why + "\n"); failed += 1 }
    }
    Log.write("athanor: nvmeprobe: " + String(found.count) + " controllers, " + String(failed) + " failed\n")
    return failed > 0 && qemu ? 2 : 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
