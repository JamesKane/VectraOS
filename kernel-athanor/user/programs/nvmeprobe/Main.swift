// [BM] nvmeprobe: every NVMe controller on the PCI bus (Athanor's NVMe library, user/nvme): its identity and namespace, LBA 0 and the GPT header read through
// its I/O queue, and on QEMU's scratch disk a pattern written and read back. It holds only the controllers userboot, its bus manager, handed
// it (pci(3)). A machine with no NVMe controller skips it, saying so.
// On QEMU a failure ends it with a code; on other hardware it says FAILED and ends with 0, so the boot goes on to its reboot.
import Nvme
import PCI
import Sys

func hex(_ v: UInt64) -> String { "0x" + String(v, radix: 16) }

/// One controller: identity, namespace, LBA 0, the GPT header, and the scratch disk's writes. nil when it all held, else why.
func probe(_ pci: PCIBus, _ f: PCIFunction) -> String? {
    let at = "athanor: nvmeprobe: " + f.place
    let d: Nvme
    do throws(Status) { d = try Nvme(bus: pci, function: f) } catch { return "would not start: status " + String(error.rawValue) }
    Log.write(at + ": " + d.model + ", serial " + d.serial + ", firmware " + d.firmware + ", NVMe " + String(d.version >> 16) + "."
              + String(d.version >> 8 & 0xff) + "\n")
    Log.write(at + ": namespace " + String(d.namespace) + ", " + String(d.sectors) + " sectors of " + String(d.sectorSize) + " bytes, "
              + (d.readOnly ? "read only" : "writable (the scratch disk)") + "\n")
    guard d.identifyMatched else { d.shutdown(); return "Identify's vendor id is not the function's: the controller's DMA did not reach memory" }
    var buffer: UInt64 = 0
    do throws(Status) {
        let page = try Memory.create(pages: 8, eager: true)
        buffer = try Memory.map(page, length: 8 * 4096, Prot.read | Prot.write)
        _ = page.release()                                                                   // mapped for the program's life
    } catch { d.shutdown(); return "no memory" }
    guard let p = unsafe UnsafeMutableRawPointer(bitPattern: UInt(buffer)) else { d.shutdown(); return "no memory" }
    do throws(Status) {
        try d.read(sector: 0, count: 1, into: p)
        let mbr = load8(buffer + 510) == 0x55 && load8(buffer + 511) == 0xaa
        try d.read(sector: 1, count: 1, into: p)
        var gpt = true
        let sig: [UInt64] = [0x45, 0x46, 0x49, 0x20, 0x50, 0x41, 0x52, 0x54]                       // "EFI PART"
        for i in 0..<8 where load8(buffer + UInt64(i)) != sig[i] { gpt = false }
        let entries = load32(buffer + 80)
        Log.write(at + ": LBA 0 " + (mbr ? "has the boot signature" : "has no boot signature") + "; LBA 1 "
                  + (gpt ? "is a GPT header (EFI PART), " + String(entries) + " entries" : "is no GPT header") + "\n")
        if !d.readOnly {
            let span = min(8 * 4096 / d.sectorSize, d.maxSectors)
            var round: UInt64 = 0
            while round < 3 {
                let sector = d.sectors / 2 + round * 17
                var k: UInt64 = 0
                let bytes = UInt64(span * d.sectorSize)
                while k < bytes { store8(buffer + k, (k &* 7 &+ round &* 31 &+ 1) & 0xff); k += 1 }
                try d.write(sector: sector, count: span, from: p)
                k = 0
                while k < bytes { store8(buffer + k, 0); k += 1 }
                try d.read(sector: sector, count: span, into: p)
                k = 0
                while k < bytes { if load8(buffer + k) != (k &* 7 &+ round &* 31 &+ 1) & 0xff { d.shutdown(); return "read back differs" }; k += 1 }
                round += 1
            }
            try d.flush()
            Log.write(at + ": wrote and read back 3 runs of " + String(span * d.sectorSize / 1024) + " KiB\n")
        } else {
            // A write to a read-only disk is refused here, before the controller sees it.
            var refused = false
            do throws(Status) { try d.write(sector: 0, count: 1, from: p) } catch { refused = error == .noRights }
            guard refused else { d.shutdown(); return "a write to a read-only disk was not refused" }
        }
    } catch { d.shutdown(); return "I/O failed: status " + String(error.rawValue) }
    var how = "polled"
    if let why = d.messageRefused { how = "polled (no message line: status " + String(why.rawValue) + ")" }
    if d.message {
        how = "by MSI-X on core " + String(d.steeredCore)
        if d.missed > 0 { how += ", " + String(d.missed) + " found by polling after the interrupt never came" }
    }
    Log.write(at + ": " + String(d.requests) + " I/O commands, " + String(d.interrupts) + " interrupts, " + how + "\n")
    d.shutdown()
    if d.message, d.missed > 0 { return "interrupts were lost" }
    return nil
}

func run(_ started: inout Started) throws(Status) -> UInt64 {
    let pci = try PCIBus(granted: &started)
    var found: [PCIFunction] = []
    for f in pci.functions where Nvme.isNvme(f) { found.append(f) }
    guard !found.isEmpty else { Log.write("athanor: nvmeprobe: skipped, no nvme\n"); return 0 }
    var failed = 0
    var qemu = false
    for f in found {
        if f.vendor == 0x1b36 { qemu = true }
        Log.write("athanor: nvmeprobe: nvme at " + f.place + ", " + String(f.vendor, radix: 16) + ":" + String(f.device, radix: 16) + "\n")
        if let why = probe(pci, f) { Log.write("athanor: nvmeprobe: " + f.place + ": FAILED: " + why + "\n"); failed += 1 }
    }
    Log.write("athanor: nvmeprobe: " + String(found.count) + " controllers, " + String(failed) + " failed\n")
    return failed > 0 && qemu ? 2 : 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
