// [BM] S6's board leg (spikes/s6-dma/PLAN.md): a Direct-stream driver killed in the middle of DMA, on a real device with
// no IOMMU in front of it (an NVMe controller: its reads are DMA writes into host frames). Run kind 5.
// The driver and the bus manager are kernel code here; the death is the kernel calling `Quarantine.death` (no lease, no EL0
// driver). What is real: the device, its DMA, its reset, the frames, the allocator, `lib/stream`.
import KernelC

#if BOARD
let nvmeCandidates: UInt64 = 2                          // [0] the Samsung 990 PRO (pci 145:0:0), [1] the Micron/Crucial P3 (pci 193:0:0)
func nvmeCandidateBase(_ i: UInt64) -> UInt64 { i == 0 ? 0x5000_0000 : 0x6000_0000 }
func nvmeCandidateRid(_ i: UInt64) -> UInt64 { i == 0 ? 0x9100 : 0xC100 }       // requester id: bus << 8 | dev << 3 | fn
let smmuPCIe: UInt64 = 0x0b01_0000
nonisolated(unsafe) var s6Mapped = false
/// The controllers' registers. Not mapped where RAM is (this image under QEMU): the leg does not run there.
func s6MapControllers() { unsafe s6Mapped = Crucible.mapRegisters(nvmeCandidateBase(0), 0x4000) && Crucible.mapRegisters(nvmeCandidateBase(1), 0x4000) }
#else
let nvmeCandidates: UInt64 = 1
func nvmeCandidateBase(_ i: UInt64) -> UInt64 { 0x1001_0000 }                  // QEMU virt: assigned by `s6QemuAssign` into the PCIe window
func nvmeCandidateRid(_ i: UInt64) -> UInt64 { 0 }
#endif

func mmio64(_ a: UInt64) -> UInt64 { UInt64(arch_mmio_read32(a)) | UInt64(arch_mmio_read32(a + 4)) << 32 }

#if !BOARD
/// QEMU `-kernel` has no firmware to assign BARs: find an NVMe controller on bus 0 of the ECAM and give it a BAR and bus mastering.
func s6QemuAssign() -> Bool {
    let ecam: UInt64 = 0x3f00_0000
    var dev: UInt64 = 0
    while dev < 32 {
        let cfg = ecam + (dev << 15)
        if arch_mmio_read32(cfg) != 0xffff_ffff && arch_mmio_read32(cfg + 8) >> 8 == 0x010802 {
            arch_mmio_write32(cfg + 0x10, 0x1001_0000); arch_mmio_write32(cfg + 0x14, 0)      // BAR0, 64-bit memory
            arch_mmio_write32(cfg + 4, arch_mmio_read32(cfg + 4) | 6)                           // memory space + bus master
            return true
        }
        dev += 1
    }
    return false
}
#endif

/// The premise check and the first look: reads only.
func s6Probe() {
    #if !BOARD
    let found = s6QemuAssign()
    console { putsRaw("S6 probe (QEMU): NVMe on the ECAM: "); putsRaw(found ? "found, BAR assigned\n" : "none (run QEMU with -device nvme)\n") }
    if !found { return }
    #endif
    var c: UInt64 = 0
    while c < nvmeCandidates {
        let base = nvmeCandidateBase(c)
        let cap = mmio64(base), vs = arch_mmio_read32(base + 8), csts = arch_mmio_read32(base + 0x1c), cc = arch_mmio_read32(base + 0x14)
        console {
            putsRaw("S6 probe: NVMe candidate "); putDecRaw(c); putsRaw(" at "); putHexRaw(base); putsRaw(": CAP "); putHexRaw(cap); putsRaw(" VS "); putHexRaw(UInt64(vs))
            putsRaw(" CC "); putHexRaw(UInt64(cc)); putsRaw(" CSTS "); putHexRaw(UInt64(csts)); putsRaw("\n")
            putsRaw("  MQES "); putDecRaw((cap & 0xffff) + 1); putsRaw(", DSTRD "); putDecRaw((cap >> 32) & 15); putsRaw(", timeout "); putDecRaw(((cap >> 24) & 0xff) * 500); putsRaw(" ms, MPSMIN "); putDecRaw((cap >> 48) & 15); putsRaw("\n")
        }
        c += 1
    }
    #if BOARD
    let cr0 = arch_mmio_read32(smmuPCIe + 0x20), gbpa = arch_mmio_read32(smmuPCIe + 0x44)
    let idr0 = arch_mmio_read32(smmuPCIe + 0x0), idr1 = arch_mmio_read32(smmuPCIe + 0x4), idr5 = arch_mmio_read32(smmuPCIe + 0x14)
    let strtab = mmio64(smmuPCIe + 0x80), cfg = arch_mmio_read32(smmuPCIe + 0x88)
    console {
        putsRaw("S6 probe: PCIe SMMUv3 at "); putHexRaw(smmuPCIe); putsRaw(": IDR0 "); putHexRaw(UInt64(idr0)); putsRaw(" IDR1 "); putHexRaw(UInt64(idr1)); putsRaw(" IDR5 "); putHexRaw(UInt64(idr5)); putsRaw("\n")
        putsRaw("  CR0 "); putHexRaw(UInt64(cr0)); putsRaw(" (SMMUEN "); putDecRaw(UInt64(cr0 & 1)); putsRaw(") GBPA "); putHexRaw(UInt64(gbpa)); putsRaw(" (ABORT "); putDecRaw(UInt64((gbpa >> 20) & 1))
        putsRaw(") STRTAB_BASE "); putHexRaw(strtab); putsRaw(" CFG "); putHexRaw(UInt64(cfg)); putsRaw(" (FMT "); putDecRaw(UInt64((cfg >> 16) & 3)); putsRaw(", LOG2SIZE "); putDecRaw(UInt64(cfg & 63)); putsRaw(")\n")
    }
    var k: UInt64 = 0
    while k < nvmeCandidates {
        let rid = nvmeCandidateRid(k)
        let ste = (strtab & 0x000f_ffff_ffff_ffc0) + rid * 64
        let linear = (cfg >> 16) & 3 == 0
        // dereference only what this kernel maps: kernel RAM (ramBase's GiB); the table is firmware's, usually elsewhere
        if linear && ste >= ramBase && ste + 64 <= ramBase + 0x4000_0000 {
            let w0 = rd(ste)
            console { putsRaw("  STE of requester id "); putHexRaw(rid); putsRaw(" at "); putHexRaw(ste); putsRaw(": word0 "); putHexRaw(w0); putsRaw(" (V "); putDecRaw(w0 & 1); putsRaw(", Config "); putDecRaw((w0 >> 1) & 7); putsRaw(")\n") }
        } else {
            console { putsRaw("  STE of requester id "); putHexRaw(rid); putsRaw(" would be at "); putHexRaw(ste); putsRaw(": NOT READ (outside the kernel's map, or not a linear table)\n") }
        }
        k += 1
    }
    #endif
}


// ---- the driver and the scenarios (PLAN: "What runs", "Safeguards"). Reads only: see `nvmeSubmit`. ----

let s6Base: UInt64 = ramBase + 0x0F00_0000
let s6Asq = s6Base, s6Acq = s6Base + 0x1000, s6Isq = s6Base + 0x2000, s6Icq = s6Base + 0x3000
let s6Ident = s6Base + 0x4000, s6IdentNS = s6Base + 0x5000
let s6St = s6Base + 0x8000                                // state words: see the s-offsets below
let s6List = s6Base + 0x1_0000, s6Recs = s6Base + 0x2_0000, s6Prp = s6Base + 0x4_0000
// state word offsets
let sLost: UInt64 = 0, sATail: UInt64 = 8, sAHead: UInt64 = 16, sAPhase: UInt64 = 24, sITail: UInt64 = 32, sIHead: UInt64 = 40
let sIPhase: UInt64 = 48, sCtrl: UInt64 = 56, sAbort: UInt64 = 64, sDone: UInt64 = 72
let s6Cmds: UInt64 = 63
#if BOARD
let s6StartLba: UInt64 = 1_000_000_000                    // inside the Samsung's free range (sectors 844,615,680 and up)
#else
let s6StartLba: UInt64 = 1_000                            // QEMU: a 64 MiB image of known words
#endif

enum FreeAtDeath: QFlaws { static var freeAtDeath: Bool { true } }
// the accounting (lib/stream), called as the death handler and the bus manager would
enum qS {
    static func end(_ f: UnsafeMutableRawPointer) -> Bool { unsafe Quarantine<NativeWorld, SoundQuarantine>.end(f) }
    static func death(_ f: UnsafeMutableRawPointer, lost: UnsafeMutableRawPointer) -> Bool { unsafe Quarantine<NativeWorld, SoundQuarantine>.death(f, lost: lost) }
    static func beginStop(_ f: UnsafeMutableRawPointer) -> UInt64 { unsafe Quarantine<NativeWorld, SoundQuarantine>.beginStop(f) }
    static func proof(_ f: UnsafeMutableRawPointer, begin: UInt64, lost: UnsafeMutableRawPointer) -> Bool { unsafe Quarantine<NativeWorld, SoundQuarantine>.proof(f, begin: begin, lost: lost) }
}
enum qF {
    static func death(_ f: UnsafeMutableRawPointer, lost: UnsafeMutableRawPointer) -> Bool { unsafe Quarantine<NativeWorld, FreeAtDeath>.death(f, lost: lost) }
}

func st(_ o: UInt64) -> UInt64 { rd(s6St + o) }
func setSt(_ o: UInt64, _ v: UInt64) { wr(s6St + o, v) }
func ctrlReg(_ off: UInt64) -> UInt32 { arch_mmio_read32(st(sCtrl) + off) }
func setCtrlReg(_ off: UInt64, _ v: UInt32) { arch_dsb_sy(); arch_mmio_write32(st(sCtrl) + off, v) }
func s6Fail(_ why: StaticString) { console { putsRaw("S6 ABORT: "); putsRaw(why); putsRaw("\n") }; setSt(sAbort, 1) }
func s6Failed() -> Bool { st(sAbort) != 0 }
func ticks(_ us: UInt64) -> UInt64 { us * (arch_cntfrq() / 1_000_000) }
func s6Wait(_ us: UInt64) { let t0 = arch_cntvct(); let n = ticks(us); while arch_cntvct() &- t0 < n {} }
func nanos(_ t: UInt64) -> UInt64 { t * 1_000_000_000 / arch_cntfrq() }

/// Disable (CC.EN = 0) and wait for CSTS.RDY = 0, at most 2 s. Returns the wait in ticks, or ~0 on a timeout.
func nvmeDisable() -> UInt64 {
    let t0 = arch_cntvct()
    setCtrlReg(0x14, 0)
    while ctrlReg(0x1c) & 1 != 0 { if arch_cntvct() &- t0 > ticks(2_000_000) { return ~0 } }
    return arch_cntvct() &- t0
}

/// THE command builder: nothing else writes a submission entry. Admin: Create I/O SQ 0x01, Create I/O CQ 0x05, Identify 0x06.
/// I/O: Read 0x02. Anything else (Write, Format, Sanitize, Delete, ...) is refused here, before any doorbell.
func nvmeSubmit(_ q: UInt64, _ opcode: UInt64, _ nsid: UInt64, _ prp1: UInt64, _ prp2: UInt64, _ d10: UInt64, _ d11: UInt64, _ d12: UInt64) {
    if q == 0 { if opcode != 0x01 && opcode != 0x05 && opcode != 0x06 { s6Fail("refused admin opcode"); return } }
    else if opcode != 0x02 { s6Fail("refused I/O opcode"); return }
    let tailOff = q == 0 ? sATail : sITail
    let depth: UInt64 = q == 0 ? 16 : 64
    let tail = st(tailOff)
    let e = (q == 0 ? s6Asq : s6Isq) + tail * 64
    var k: UInt64 = 0
    while k < 64 { wr(e + k, 0); k += 8 }
    s6Entry(e, opcode, tail, nsid, prp1, prp2, d10, d11, d12)
    setSt(tailOff, (tail + 1) % depth)
}
func s6Entry(_ e: UInt64, _ opcode: UInt64, _ cid: UInt64, _ nsid: UInt64, _ prp1: UInt64, _ prp2: UInt64, _ d10: UInt64, _ d11: UInt64, _ d12: UInt64) {
    w32(e + 0, UInt32(opcode | cid << 16)); w32(e + 4, UInt32(nsid))
    wr(e + 24, prp1); wr(e + 32, prp2)
    w32(e + 40, UInt32(truncatingIfNeeded: d10)); w32(e + 44, UInt32(truncatingIfNeeded: d11)); w32(e + 48, UInt32(truncatingIfNeeded: d12))
}
func w32(_ a: UInt64, _ v: UInt32) { unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(a))!.pointee = v }
func r32(_ a: UInt64) -> UInt32 { unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(a))!.pointee }
func r8(_ a: UInt64) -> UInt64 { unsafe UInt64(UnsafeMutablePointer<UInt8>(bitPattern: UInt(a))!.pointee) }

func nvmeRingAdmin() { arch_dc_cvac(s6Asq, 1024); setCtrlReg(0x1000, UInt32(st(sATail))) }
func nvmeRingIo() { arch_dc_cvac(s6Isq, 4096); setCtrlReg(0x1008, UInt32(st(sITail))) }

/// One admin command, to completion: its status (0 = success), or ~0 on a timeout.
func nvmeAdmin(_ opcode: UInt64, _ nsid: UInt64, _ prp1: UInt64, _ prp2: UInt64, _ d10: UInt64, _ d11: UInt64) -> UInt64 {
    nvmeSubmit(0, opcode, nsid, prp1, prp2, d10, d11, 0)
    if s6Failed() { return ~0 }
    nvmeRingAdmin()
    let head = st(sAHead), t0 = arch_cntvct()
    let c = s6Acq + head * 16
    while true {
        arch_dc_ivac(c, 16)
        let dw3 = r32(c + 12)
        if UInt64(dw3 >> 16) & 1 == st(sAPhase) {
            let nh = (head + 1) % 16
            if nh == 0 { setSt(sAPhase, st(sAPhase) ^ 1) }
            setSt(sAHead, nh)
            setCtrlReg(0x1004, UInt32(nh))
            return UInt64(dw3 >> 17)
        }
        if arch_cntvct() &- t0 > ticks(2_000_000) { return ~0 }
    }
}

func zeroRange(_ a: UInt64, _ n: UInt64) { var k: UInt64 = 0; while k < n { wr(a + k, 0); k += 8 }; arch_dc_cvac(a, n) }

nonisolated(unsafe) var s6Mdts_: UInt64 = 0

/// A fresh start: disable, zero the queues, enable, one Identify of the controller (into `s6Ident`) and of the namespace, create the
/// I/O queue pair. `ident` runs the first board stage's check: the model string seen before and after an invalidate.
func nvmeInit(_ base: UInt64, ident: Bool) -> Bool {
    setSt(sCtrl, base)
    if nvmeDisable() == ~0 { s6Fail("controller would not disable"); return false }
    zeroRange(s6Asq, 0x1000); zeroRange(s6Acq, 0x1000); zeroRange(s6Isq, 0x1000); zeroRange(s6Icq, 0x1000)
    setSt(sATail, 0); setSt(sAHead, 0); setSt(sAPhase, 1); setSt(sITail, 0); setSt(sIHead, 0); setSt(sIPhase, 1)
    setCtrlReg(0x24, (15 << 16) | 15)
    arch_dsb_sy()
    arch_mmio_write32(base + 0x28, UInt32(truncatingIfNeeded: s6Asq)); arch_mmio_write32(base + 0x2c, UInt32(s6Asq >> 32))
    arch_mmio_write32(base + 0x30, UInt32(truncatingIfNeeded: s6Acq)); arch_mmio_write32(base + 0x34, UInt32(s6Acq >> 32))
    setCtrlReg(0x14, 1 | (6 << 16) | (4 << 20))                   // EN, 4 KiB pages, 64-byte SQEs, 16-byte CQEs
    let t0 = arch_cntvct()
    while ctrlReg(0x1c) & 1 == 0 { if arch_cntvct() &- t0 > ticks(5_000_000) { s6Fail("controller would not become ready"); return false } }
    // the Identify of the controller: the buffer is pre-filled and cleaned, so a stale line is told from the device's write
    var k: UInt64 = 0
    while k < 4096 { wr(s6Ident + k, 0xA5A5_A5A5_A5A5_A5A5); k += 8 }
    arch_dc_cvac(s6Ident, 4096)
    if nvmeAdmin(0x06, 0, s6Ident, 0, 1, 0) != 0 { s6Fail("Identify controller failed"); return false }
    let before = rd(s6Ident + 24)                                 // read WITHOUT an invalidate: stale if the DMA is not coherent
    arch_dc_ivac(s6Ident, 4096)
    let model0 = rd(s6Ident + 24)
    if ident {
        console {
            putsRaw("S6 ident: model \""); var i: UInt64 = 0
            while i < 40 { let ch = UInt8(truncatingIfNeeded: rd(s6Ident + 24 + (i & ~7)) >> ((i & 7) * 8)); putc(ch >= 32 && ch < 127 ? ch : 32); i += 1 }
            putsRaw("\"; frame at "); putHexRaw(s6Ident); putsRaw("; seen without an invalidate: "); putsRaw(before != 0xA5A5_A5A5_A5A5_A5A5 ? "YES (coherent)" : "NO (stale until invalidated)")
            putsRaw("; after: "); putsRaw(model0 != 0xA5A5_A5A5_A5A5_A5A5 ? "arrived" : "DID NOT ARRIVE"); putsRaw("\n")
        }
    }
    if model0 == 0xA5A5_A5A5_A5A5_A5A5 { s6Fail("the device does not write the frame where the kernel says it is"); return false }
    let mdts = r8(s6Ident + 77)
    s6Mdts_ = mdts
    zeroRange(s6IdentNS, 0x1000)
    if nvmeAdmin(0x06, 1, s6IdentNS, 0, 0, 0) != 0 { s6Fail("Identify namespace failed"); return false }
    arch_dc_ivac(s6IdentNS, 4096)
    if ident {
        let nsze = rd(s6IdentNS), flbas = r8(s6IdentNS + 26) & 15
        let lbaf = UInt64(r32(s6IdentNS + 128 + flbas * 4)), lbads = (lbaf >> 16) & 255
        console { putsRaw("S6 ident: MDTS "); putDecRaw(mdts); putsRaw(", NSZE "); putDecRaw(nsze); putsRaw(" sectors, LBADS "); putDecRaw(lbads); putsRaw(" (sector "); putDecRaw(1 << lbads); putsRaw(" bytes)\n") }
    }
    if nvmeAdmin(0x05, 0, s6Icq, 0, (63 << 16) | 1, 1) != 0 { s6Fail("Create I/O CQ failed"); return false }
    if nvmeAdmin(0x01, 0, s6Isq, 0, (63 << 16) | 1, (1 << 16) | 1) != 0 { s6Fail("Create I/O SQ failed"); return false }
    return true
}

func pagesPerCommand() -> UInt64 { s6Mdts_ == 0 || s6Mdts_ > 6 ? 64 : (1 << s6Mdts_) }

/// Submit `s6Cmds` reads of `pages` pages each into the lent frames, one doorbell.
func submitReads(_ pages: UInt64, _ lba0: UInt64) {
    var c: UInt64 = 0
    while c < s6Cmds {
        let first = rd(s6List + c * pages * 8)
        var prp2: UInt64 = 0
        if pages == 2 { prp2 = rd(s6List + (c * pages + 1) * 8) }
        else if pages > 2 {
            let lp = s6Prp + c * 4096
            var j: UInt64 = 1
            while j < pages { wr(lp + (j - 1) * 8, rd(s6List + (c * pages + j) * 8)); j += 1 }
            arch_dc_cvac(lp, 4096)
            prp2 = lp
        }
        let lba = lba0 + c * pages * 8                              // 512-byte sectors, 8 per page (LBADS 9 is checked)
        nvmeSubmit(1, 0x02, 1, first, prp2, lba & 0xffff_ffff, lba >> 32, pages * 8 - 1)
        if s6Failed() { return }
        c += 1
    }
    nvmeRingIo()
}

/// Completions seen so far on the I/O queue (consumes them).
func ioCompleted() -> UInt64 {
    var n: UInt64 = 0
    while true {
        let head = st(sIHead), c = s6Icq + head * 16
        arch_dc_ivac(c, 16)
        let dw3 = r32(c + 12)
        if UInt64(dw3 >> 16) & 1 != st(sIPhase) { return n }
        if dw3 >> 17 != 0 { setSt(sDone, st(sDone) | 0x100) }     // an error status: reported
        let nh = (head + 1) % 64
        if nh == 0 { setSt(sIPhase, st(sIPhase) ^ 1) }
        setSt(sIHead, nh); n += 1
    }
}

func s6Rec(_ i: UInt64) -> UnsafeMutableRawPointer { unsafe raw(s6Recs + i * 32) }
func lostLoad() -> UInt64 { unsafe NativeWorld.load(UnsafeRawPointer(unsafe raw(s6St + sLost)), .relaxed) }

// ---- one scenario ----
// kind 0 G (graceful), 1 Q (death, stop, proof), 2 A (release at death, no stop), 3 C (Q, then the dead driver's doorbell replayed)
struct Outcome { var outstanding: UInt64 = 0; var landed: UInt64 = 0; var late: UInt64 = 0; var lateFrames: UInt64 = 0; var freed: UInt64 = 0
                 var lost: UInt64 = 0; var resetTicks: UInt64 = 0; var ok: Bool = false }

func s6Scenario(_ base: UInt64, _ kind: UInt64, _ us: UInt64, _ salt: UInt64) -> Outcome {
    var o = Outcome()
    if !nvmeInit(base, ident: false) { return o }
    let pages = pagesPerCommand(), n = s6Cmds * pages
    if n * 8 > 0x1_0000 { s6Fail("too many frames"); return o }
    // the lent frames
    var i: UInt64 = 0
    while i < n {
        let f = KFrames.alloc()
        if f == 0 { s6Fail("out of frames"); return o }
        wr(s6List + i * 8, framePA(f))
        wr(s6Recs + i * 32, 0); wr(s6Recs + i * 32 + 8, 0); wr(s6Recs + i * 32 + 16, 0)
        var k: UInt64 = 0
        let pa = framePA(f)
        while k < 4096 { wr(pa + k, 0x5151_5151_5151_5151); k += 8 }
        arch_dc_cvac(pa, 4096)
        i += 1
    }
    setSt(sLost, 0); setSt(sDone, 0)
    // the stream starts: reads into the lent frames
    submitReads(pages, s6StartLba)
    if s6Failed() { return o }
    s6Wait(us)
    let done = ioCompleted()
    o.outstanding = s6Cmds &- done
    i = 0
    while i < n { let pa = rd(s6List + i * 8); arch_dc_ivac(pa, 64); if rd(pa) != 0x5151_5151_5151_5151 { o.landed += 1 }; i += 1 }
    let lostWord = unsafe raw(s6St + sLost)
    var begin: (UInt64) = 0
    var freeNow: UInt64 = 0                                         // frames whose release the accounting allowed
    if kind == 0 {                                                  // graceful: wait for the device to finish, then `end`
        let t0 = arch_cntvct(); var total = done
        while total < s6Cmds { total += ioCompleted(); if arch_cntvct() &- t0 > ticks(2_000_000) { s6Fail("reads did not complete"); return o } }
        o.outstanding = 0
        if st(sDone) & 0x100 != 0 { s6Fail("a read completed with an error status"); return o }
        i = 0; while i < n { if unsafe qS.end(s6Rec(i)) { freeNow += 1 } ; i += 1 }
    } else if kind == 2 {                                           // the flaw: the frame is released at the death, the device runs on
        i = 0; while i < n { if unsafe qF.death(s6Rec(i), lost: lostWord) { freeNow += 1 }; i += 1 }
    } else {
        i = 0; while i < n { if unsafe qS.death(s6Rec(i), lost: lostWord) { freeNow += 1 }; i += 1 }
        o.lost = lostLoad()
        // the bus manager: sample the proof words BEFORE the stop is requested, then the stop, then the proofs
        var samples: UInt64 = 0
        i = 0; while i < n { wr(s6Prp + 0x3F000 + i * 8, unsafe qS.beginStop(s6Rec(i))); samples += 1; i += 1 }
        let rt = nvmeDisable()
        if rt == ~0 { s6Fail("the stop never completed: frames stay quarantined (correct), leg stops"); return o }
        o.resetTicks = rt
        if kind == 3 { setCtrlReg(0x1008, UInt32(st(sITail))) }      // the dead driver's last programming, replayed after the stop
        i = 0; while i < n { if unsafe qS.proof(s6Rec(i), begin: rd(s6Prp + 0x3F000 + i * 8), lost: lostWord) { freeNow += 1 }; i += 1 }
        _ = begin; begin = samples
    }
    o.freed = freeNow
    // the check: canary the lent addresses directly, clean to RAM, wait, invalidate, compare. The LAST 4 pages of every command
    // are canaried FIRST and alone (252 frames: microseconds): the device writes a command front to back, so these are what it
    // writes last, and a sweep of all 4032 frames is slower than the device's remaining work (the first board run's control A
    // was blind for that reason). The other frames follow.
    var pass: UInt64 = 0
    while pass < 2 {
        i = 0
        while i < n {
            if (i % pages >= pages - 4) == (pass == 0) {
                let pa = rd(s6List + i * 8); var k: UInt64 = 0
                while k < 4096 { wr(pa + k, ((pa &+ k) &* 0x9E37_79B9_7F4A_7C15) ^ salt | 1); k += 8 }
                arch_dc_cvac(pa, 4096)
            }
            i += 1
        }
        pass += 1
    }
    s6Wait(20_000)
    i = 0
    while i < n {
        let pa = rd(s6List + i * 8); var k: UInt64 = 0, bad: UInt64 = 0
        arch_dc_ivac(pa, 4096)
        while k < 4096 { if rd(pa + k) != (((pa &+ k) &* 0x9E37_79B9_7F4A_7C15) ^ salt | 1) { bad += 1 }; k += 8 }
        o.late += bad; if bad != 0 { o.lateFrames += 1 }
        i += 1
    }
    o.lost = lostLoad()
    // cleanup: the device stopped for the next run (in A it was still running: stop it now, after the check)
    if kind == 0 || kind == 2 { _ = nvmeDisable() }
    // give the frames back (the allocator writes its links into them: after the check)
    if kind == 2 || freeNow == n || kind == 0 {
        i = 0; while i < n { KFrames.free(UInt32((rd(s6List + i * 8) - framesBase) >> 12)); i += 1 }
    }
    o.ok = true
    return o
}

func s6Run(_ r: Run) {
    #if BOARD
    guard unsafe s6Mapped else { s6Fail("no controllers at the board's addresses"); return }
    #endif
    s6Probe()
    #if BOARD
    let which: UInt64 = 0                                           // the Samsung: candidate 0 (the Crucial holds the root file system)
    #else
    let which: UInt64 = 0
    #endif
    let base = nvmeCandidateBase(which)
    zeroRange(s6St, 0x1000)
    if !nvmeInit(base, ident: true) { return }
    #if S6IDENT
    _ = nvmeDisable()
    console { putsRaw("S6: identify stage done; controller disabled\n") }
    return
    #else
    // namespace check: 512-byte sectors, and the range inside it
    let nsze = rd(s6IdentNS), flbas = r8(s6IdentNS + 26) & 15
    let lbads = (UInt64(r32(s6IdentNS + 128 + flbas * 4)) >> 16) & 255
    if lbads != 9 || nsze < s6StartLba + 63 * 64 * 8 + 1 { s6Fail("the namespace is not 512-byte sectors, or the range is outside it"); return }
    _ = nvmeDisable()
    var qBad: UInt64 = 0, qOut: UInt64 = 0, aLate: UInt64 = 0, aOut: UInt64 = 0, cLate: UInt64 = 0, gBad: UInt64 = 0, rep: UInt64 = 0
    var rtMin: UInt64 = ~0, rtMax: UInt64 = 0, rtSum: UInt64 = 0, rtN: UInt64 = 0
    let plan: UInt64 = 52                                         // 2 G, 20 Q, 20 A, 10 C
    while rep < plan && !s6Failed() {
        let kind: UInt64 = rep < 2 ? 0 : (rep < 22 ? 1 : (rep < 42 ? 2 : 3))
        let j: UInt64 = rep < 2 ? rep : (rep < 22 ? rep - 2 : (rep < 42 ? rep - 22 : (rep - 42) * 2))
        let us = 20 + j * 20
        let o = s6Scenario(base, kind, us, 0x1234_5678_9ABC_DEF0 &+ rep &* 0x1111)
        if !o.ok { break }
        console {
            putsRaw("S6 rep "); putDecRaw(rep); putsRaw(kind == 0 ? " G" : (kind == 1 ? " Q" : (kind == 2 ? " A" : " C")))
            putsRaw(": T "); putDecRaw(us); putsRaw(" us, outstanding "); putDecRaw(o.outstanding); putsRaw(", frames with data "); putDecRaw(o.landed)
            putsRaw(", late words "); putDecRaw(o.late); putsRaw(" in "); putDecRaw(o.lateFrames); putsRaw(" frames, lost at death "); putDecRaw(o.lost)
            putsRaw(", freed "); putDecRaw(o.freed); putsRaw(", stop "); putDecRaw(nanos(o.resetTicks) / 1000); putsRaw(" us\n")
        }
        if kind == 1 || kind == 3 {
            if kind == 1 && o.outstanding != 0 { qOut += 1 }
            if o.late != 0 || o.freed != s6Cmds * pagesPerCommand() || st(sLost) != 0 { if kind == 1 { qBad += 1 } else { cLate += 1 } }
            if o.resetTicks != 0 { rtN += 1; rtSum += o.resetTicks; if o.resetTicks < rtMin { rtMin = o.resetTicks }; if o.resetTicks > rtMax { rtMax = o.resetTicks } }
        } else if kind == 2 { if o.late != 0 { aLate += 1 }; if o.outstanding != 0 { aOut += 1 } }
        else { if o.late != 0 || o.freed != s6Cmds * pagesPerCommand() { gBad += 1 } }
        rep += 1
    }
    console {
        putsRaw("S6 summary: Q with commands outstanding "); putDecRaw(qOut); putsRaw(" of 20, Q bad "); putDecRaw(qBad)
        putsRaw("; A with outstanding "); putDecRaw(aOut); putsRaw(", A reps with late writes "); putDecRaw(aLate)
        putsRaw("; C bad "); putDecRaw(cLate); putsRaw("; G bad "); putDecRaw(gBad)
        if rtN != 0 { putsRaw("; stop min/mean/max us "); putDecRaw(nanos(rtMin) / 1000); putsRaw("/"); putDecRaw(nanos(rtSum / rtN) / 1000); putsRaw("/"); putDecRaw(nanos(rtMax) / 1000) }
        putsRaw("\n")
        let pass = !s6Failed() && rep == plan && qOut >= 15 && qBad == 0 && aLate >= 1 && cLate == 0 && gBad == 0
        putsRaw("S6 verdict: "); putsRaw(pass ? "board leg PASSES (R1)\n" : "NOT passed (R1)\n")
    }
    #endif
}
