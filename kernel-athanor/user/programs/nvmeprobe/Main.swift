// [BM] nvmeprobe: every NVMe controller on the PCI bus (Athanor's NVMe library, user/nvme): its identity and namespace, LBA 0 and the GPT header read through
// its I/O queue, and on QEMU's scratch disk a pattern written and read back. First it says how each SMMUv3 the IORT names was left by
// firmware (CR0, GBPA and, for each controller, its stream table entry), read only. A machine with no NVMe controller skips it, saying so.
// On QEMU a failure ends it with a code; on other hardware it says FAILED and ends with 0, so the boot goes on to its reboot.
import Nvme
import PCI
import Sys

func hex(_ v: UInt64) -> String { "0x" + String(v, radix: 16) }

func word(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
    var v: UInt64 = 0, i = n - 1
    while i >= 0 { if at + i < b.count { v = v << 8 | UInt64(b[at + i]) }; i -= 1 }
    return v
}

/// Each SMMUv3 node of the IORT: its registers' base.
func smmus(_ pci: PCIBus) -> [UInt64] {
    guard let iort = try? pci.acpiTable(0x5452_4f49) else { return [] }
    var out: [UInt64] = []
    let count = Int(word(iort, 36, 4))
    var at = Int(word(iort, 40, 4)), n = 0
    while n < count, at + 24 <= iort.count {
        let type = iort[at], length = Int(word(iort, at + 1, 2))
        if type == 4 { out.append(word(iort, at + 16, 8)) }
        guard length > 0 else { break }
        at += length; n += 1
    }
    return out
}

/// How firmware left an SMMUv3 (registers read, nothing written), and the stream table entry of each requester id given (the IORT routes the
/// Sky1's requester ids one to one into its PCIe unit).
func reportSmmu(_ pci: PCIBus, _ base: UInt64, _ requesters: [UInt64]) {
    guard let r = try? pci.window(base, 0x1000) else { Log.write("athanor: nvmeprobe: smmu at " + hex(base) + ": registers not mapped\n"); return }
    let cr0 = mmioRead(r + 0x20, width: 4), gbpa = mmioRead(r + 0x44, width: 4)
    let strtab = mmioRead(r + 0x80, width: 4) | mmioRead(r + 0x84, width: 4) << 32, cfg = mmioRead(r + 0x88, width: 4)
    Log.write("athanor: nvmeprobe: smmu at " + hex(base) + ": SMMUEN " + String(cr0 & 1) + ", CR0 " + hex(cr0) + ", GBPA " + hex(gbpa)
              + ", stream table " + hex(strtab & 0x000f_ffff_ffff_ffc0) + " format " + String(cfg >> 16 & 3) + " log2size " + String(cfg & 0x3f) + "\n")
    guard cr0 & 1 != 0, cfg >> 16 & 3 == 0 else { return }
    let table = strtab & 0x000f_ffff_ffff_ffc0
    for sid in requesters where sid < 1 << (cfg & 0x3f) {
        guard let e = try? pci.window(table + sid * 64, 64) else {
            Log.write("athanor: nvmeprobe: smmu stream " + hex(sid) + ": its entry is not readable\n"); continue
        }
        let w0 = mmioRead(e, width: 4), w1 = mmioRead(e + 4, width: 4)
        let config = w0 >> 1 & 7
        let kind = w0 & 1 == 0 ? "invalid (aborts)" : config == 4 ? "bypass" : config == 0 ? "abort" : config & 1 != 0 ? "stage 1 translates" : "stage 2 translates"
        Log.write("athanor: nvmeprobe: smmu stream " + hex(sid) + ": " + kind + ", words " + hex(w0) + " " + hex(w1) + "\n")
    }
}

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

func run() throws(Status) -> UInt64 {
    let pci = try PCIBus(lease: Lease.root())
    var found: [PCIFunction] = []
    for f in pci.functions where Nvme.isNvme(f) { found.append(f) }
    guard !found.isEmpty else { Log.write("athanor: nvmeprobe: skipped, no nvme\n"); return 0 }
    var requesters: [UInt64] = []
    for f in found { requesters.append(f.requester) }
    for base in smmus(pci) { reportSmmu(pci, base, requesters) }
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
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
