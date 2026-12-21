// [BM] The amd64 Crucible (core/CrucibleSurface.swift). Memory is mapped one to one under the kernel's own tables (start.S): a boot PML4
// whose one entry names a PDPT of 1 GiB pages. A domain's root is a PML4 whose entry 0 names its own PDPT: entries 0 to 127 are the boot
// PDPT's (the kernel's, supervisor only), entries 128 to 511 are the user window [128 GiB, 512 GiB), as on arm64.
import KernelC

enum Crucible: CrucibleSurface, CrucibleTranslation, CrucibleCpu, CrucibleContext {
    static var ramBase: UInt64 { 0x1_0000_0000 }

    @inline(__always) static func readWord(_ address: UInt64) -> UInt64 {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee
    }
    @inline(__always) static func pointer(_ address: UInt64) -> UnsafeMutableRawPointer {
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))!
    }
    @inline(__always) static func writeWord(_ address: UInt64, _ value: UInt64) {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
    }
    static func zeroPage(_ address: UInt64) { arch_zero_page(address) }

    // The direct map: start.S maps GiB 0 to 6; every other RAM the loader left is mapped here from the range table, in 1 GiB pages where a
    // GiB is whole and in 2 MiB pages elsewhere (design 07 §4), never executable. Page-directory tables come from a pool in .bss.
    nonisolated(unsafe) private static var poolUsed: UInt64 = 0
    private static let gib: UInt64 = 1 << 30, mib2: UInt64 = 2 << 20
    private static let present: UInt64 = 1, writableBit: UInt64 = 2, userBit: UInt64 = 4, large: UInt64 = 0x80, nx: UInt64 = 1 << 63
    private static let addressMask: UInt64 = 0x000f_ffff_ffff_f000

    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> (base: UInt64, size: UInt64)? {
        guard size > 0, base + size > base, base + size <= 512 * gib else { return nil }
        let pdpt = arch_boot_pdpt()
        let attrs = present | large | nx | (writable ? writableBit : 0)
        var lo = base, hi = base + size
        var g = base >> 30
        while g <= (base + size - 1) >> 30 {
            let gStart = g << 30
            let from = max(base, gStart), to = min(base + size, gStart + gib)
            let slot = pdpt + g * 8
            var entry = readWord(slot)
            if entry & present != 0, entry & large != 0 {                // a 1 GiB page already: ours only if identity
                guard entry & addressMask == gStart else { return nil }
                if !writable || entry & writableBit != 0 { g += 1; continue }   // as it is is enough
                guard poolUsed < 16 else { return nil }                   // read-only (bootfs's GiB) and wanted writable: 512 leaves with its attributes
                let table = arch_dmap_pool() + poolUsed * 4096
                poolUsed += 1
                var i: UInt64 = 0
                while i < 512 { writeWord(table + i * 8, (gStart + i * mib2) | (entry & ~addressMask) | writableBit); i += 1 }
                writeWord(slot, table | present | writableBit); arch_tlb_flush_all()
                g += 1; continue
            }
            if entry == 0, from == gStart, to == gStart + gib {
                writeWord(slot, gStart | attrs)
            } else {
                if entry != 0 && entry & large != 0 { return nil }
                var table = entry & addressMask
                let a = (from + mib2 - 1) & ~(mib2 - 1), b = to & ~(mib2 - 1)
                if g == base >> 30 { lo = a }
                if g == (base + size - 1) >> 30 { hi = b }
                guard b > a else { return nil }
                if entry != 0, !writable, covered(table, gStart, from, to) { g += 1; continue }
                if entry == 0 {
                    guard poolUsed < 16 else { return nil }
                    table = arch_dmap_pool() + poolUsed * 4096
                    poolUsed += 1
                    writeWord(slot, table | present | writableBit)
                }
                var m = a
                while m < b { writeWord(table + ((m - gStart) >> 21) * 8, m | attrs); m += mib2 }
            }
            g += 1
        }
        arch_tlb_flush_all()
        return hi > lo ? (lo, hi - lo) : nil
    }

    private static func covered(_ table: UInt64, _ gStart: UInt64, _ from: UInt64, _ to: UInt64) -> Bool {
        var m = from & ~(mib2 - 1)
        while m < to {
            let e = readWord(table + ((m - gStart) >> 21) * 8)
            if e & present == 0 || e & large == 0 || e & addressMask != m { return false }
            m += mib2
        }
        return true
    }
}

// MARK: translation, 4 KiB pages, 39-bit user addresses: PML4[0] -> PDPT[128...] -> PD -> PT.
extension Crucible {
    static var userBase: UInt64 { 128 * gib }
    static var userLimit: UInt64 { 512 * gib }

    private static func pdpt(of root: UInt64) -> UInt64 { readWord(root & addressMask) & addressMask }

    static func newRoot(tableFrame: () -> UInt64?) -> UInt64? {
        guard let pml4 = tableFrame() else { return nil }
        guard let top = tableFrame() else { return nil }
        let boot = arch_boot_pdpt()
        var i: UInt64 = 0
        while i < 128 { writeWord(top + i * 8, readWord(boot + i * 8)); i += 1 }      // the kernel's own mappings
        writeWord(pml4, top | present | writableBit | userBit)
        return pml4
    }

    /// The physical address of the page-table entry for `va`, creating the tables on the way when `create`.
    private static func slot(_ root: UInt64, _ va: UInt64, create: Bool, frame: () -> UInt64?) -> UInt64? {
        guard va >= userBase, va < userLimit else { return nil }
        var t = pdpt(of: root)
        var shift: UInt64 = 30
        while shift > 12 {
            let at = t + ((va >> shift) & 0x1ff) * 8
            var e = readWord(at)
            if e & present == 0 {
                guard create, e == 0, let next = frame() else { return nil }
                e = next | present | writableBit | userBit
                writeWord(at, e)
            }
            t = e & addressMask
            shift -= 9
        }
        return t + ((va >> 12) & 0x1ff) * 8
    }

    private static func entry(_ pa: UInt64, _ access: Access) -> UInt64 {
        pa | present | userBit | 0x60 | (access.isDevice ? 0x18 : 0) | (access.canWrite ? writableBit : 0) | (access.canExec ? 0 : nx)      // accessed and dirty set: the walker never writes them
    }

    static func map(_ root: UInt64, _ va: UInt64, _ pa: UInt64, _ access: Access, tableFrame: () -> UInt64?) -> Bool {
        guard va & 4095 == 0, pa & 4095 == 0, let s = slot(root, va, create: true, frame: tableFrame), readWord(s) == 0 else { return false }
        writeWord(s, entry(pa, access))
        return true
    }

    static func unmap(_ root: UInt64, _ va: UInt64) -> UInt64? {
        guard let s = slot(root, va, create: false, frame: { nil }), readWord(s) & present != 0 else { return nil }
        let pa = readWord(s) & addressMask
        writeWord(s, 0)
        shootdown(va)
        return pa
    }

    static func protect(_ root: UInt64, _ va: UInt64, _ access: Access) -> Bool {
        guard let s = slot(root, va, create: false, frame: { nil }), readWord(s) & present != 0 else { return false }
        writeWord(s, entry(readWord(s) & addressMask, access))
        shootdown(va)
        return true
    }

    /// Every core that may hold the page's translation drops it: each other core is asked by IPI and waited for. The wait serves this core's own
    /// requests (two cores may ask each other at once, each with its interrupts off) and looks for a warm boot: a core parked for one never
    /// answers, so the waiter parks too (or, on core 0, goes on into the new kernel).
    private static func shootdown(_ va: UInt64) {
        arch_invlpg(va)
        askEveryOtherCore()
    }
    /// Every other core flushes its TLB and loads its I/O ports again (`refreshPorts`), and is waited for.
    private static func askEveryOtherCore() {
        guard smpBase != 0, coresOnline > 1 else { return }
        let me = currentCore, n = Int(coresOnline)
        var c = 0
        while c < n {                                                          // ask every other core, then wait for each
            if c != me { askFlush(c) }
            c += 1
        }
        c = 0
        while c < n {
            if c != me { while !flushed(c) { serviceFlush(); warmCheck(); arch_pause() } }
            c += 1
        }
    }
    // A core's request count and the count it has served (Smp): a request is served when `done` reaches the count the asker saw.
    private static func askFlush(_ core: Int) {
        _ = Smp.add(Smp.flushRequests + UInt64(core), 1)
        kickShootdown(core)
    }
    private static func flushed(_ core: Int) -> Bool { Smp.load(Smp.flushDone + UInt64(core)) >= Smp.load(Smp.flushRequests + UInt64(core)) }
    private static func kickShootdown(_ core: Int) { sendIpi(apic: Handoff.word(16 + UInt64(core)), low: 0x4000 | shootdownVector) }
    /// This core serves what has been asked of it: one full flush answers every request counted before it.
    static func serviceFlush() {
        guard smpBase != 0 else { return }
        let me = UInt64(currentCore)
        let asked = Smp.load(Smp.flushRequests + me)
        if Smp.load(Smp.flushDone + me) < asked { arch_tlb_flush_all(); refreshPorts(); Smp.store(Smp.flushDone + me, asked) }
    }

    static func translate(_ root: UInt64, _ va: UInt64) -> (pa: UInt64, access: Access)? {
        guard let s = slot(root, va & ~4095, create: false, frame: { nil }) else { return nil }
        let e = readWord(s)
        guard e & present != 0 else { return nil }
        let bits: UInt8 = 1 | (e & writableBit != 0 ? 2 : 0) | (e & nx == 0 ? 4 : 0)
        return ((e & addressMask) + (va & 4095), Access(bits: bits))
    }

    static func destroyRoot(_ root: UInt64, release: (UInt64) -> Void) {
        let top = pdpt(of: root)
        var i: UInt64 = 128
        while i < 512 {
            let e1 = readWord(top + i * 8)
            if e1 & present != 0 {
                let pd = e1 & addressMask
                var j: UInt64 = 0
                while j < 512 {
                    let e2 = readWord(pd + j * 8)
                    if e2 & present != 0 {
                        release(e2 & addressMask)                 // the table; its pages are the mappings' (and the support page is the kernel's)
                    }
                    j += 1
                }
                release(pd)
            }
            i += 1
        }
        release(top)
        release(root & addressMask)
        arch_tlb_flush_all()
    }

    /// Makes `root` the user address space of this core.
    static func activate(_ root: UInt64) { arch_set_cr3(root & addressMask) }
    /// Back to the boot tables.
    static func activateBoot() { arch_set_cr3(arch_boot_pml4()); loadPorts(0) }
    static func consoleWrite(_ a: UInt64, _ count: UInt64) {
        console {
            var i: UInt64 = 0
            while i < count { putc(UInt8(truncatingIfNeeded: readWord((a + i) & ~7) >> (((a + i) & 7) * 8))); i += 1 }
        }
    }
}

// MARK: cores and context. A frame is the trap's saved state, 22 words: rax rbx rcx rdx rsi rdi rbp r8 to r15, vector, error, rip, cs,
// rflags, rsp, ss. A call's number is rax, its arguments rdi rsi rdx r10 r8 r9, its results rax rdi rsi rdx r8 (abi.h).
extension Crucible {
    static var coreCount: Int { Int(coresOnline) }
    static var currentCore: Int { Int(arch_core_index()) }
    static let kickVector: UInt64 = 48, shootdownVector: UInt64 = 49
    /// A fixed interrupt to the core: it leaves `hlt`, and the handler (Trap.swift) returns at once; what woke it is in memory.
    static func kick(_ core: Int) { sendIpi(apic: Handoff.word(16 + UInt64(core)), low: 0x4000 | kickVector) }

    /// One write of the LAPIC's interrupt command register (its high half names the target by APIC id), then until it has been taken.
    static func sendIpi(apic: UInt64, low: UInt64) {
        arch_mmio_write32(lapic(0x310), UInt32(truncatingIfNeeded: apic << 24))
        arch_mmio_write32(lapic(0x300), UInt32(truncatingIfNeeded: low))
        while arch_mmio_read32(lapic(0x300)) & 0x1000 != 0 { arch_pause() }
    }
    /// Waits for hardware that has its own pace (a core waking from INIT): the TSC says when.
    static func stall(microseconds us: UInt64) {
        let t0 = arch_rdtsc(), span = tscHz / 1_000_000 * us
        while arch_rdtsc() &- t0 < span { arch_pause() }
    }
    /// A spin lock's wait: another core's shootdown may be waiting for this one, which it cannot get with interrupts masked, so the wait answers it;
    /// and the lock's holder may be in that wait when a warm boot comes, parked or waiting for every core to park, so the wait looks for one too.
    static func relax() { arch_pause(); serviceFlush(); warmCheck() }
    static func syncCode(_ physical: UInt64) {}
    static var counterHz: UInt64 { tscHz }
    static var counterKind: UInt64 { 2 }
    // The random source (core/Random.swift): RDSEED where CPUID says so, else RDRAND (Ivy Bridge, the baseline, has RDRAND only).
    static var randomState: UInt64 { arch_random_state() }
    static var hardwareRandomKind: UInt64 { arch_cpuid_ebx7() & (1 << 18) != 0 ? 1 : (arch_cpuid_ecx1() & (1 << 30) != 0 ? 2 : 0) }
    static func hardwareRandom() -> UInt64? {
        var v: UInt64 = 0
        let kind = hardwareRandomKind
        let got = withUnsafeMutablePointer(to: &v) { p in kind == 1 ? unsafe arch_rdseed(p) : (kind == 2 ? unsafe arch_rdrand(p) : 0) }
        if got == 0, kind == 1 { let again = withUnsafeMutablePointer(to: &v) { p in unsafe arch_rdrand(p) }; return again != 0 ? v : nil }   // RDSEED drained: RDRAND
        return got != 0 ? v : nil
    }
    static func setThreadPointer(_ value: UInt64) { arch_wrmsr(0xc0000100, value) }
    static var timerArmed: Bool { hasTscDeadline ? arch_rdmsr(0x6e0) != 0 : arch_mmio_read32(lapic(0x390)) != 0 }


    // Time: the TSC, in nanoseconds at the rate the loader measured (handoff word 7). Two parts: a count times 10^9 does not fit 64 bits.
    private static var tscHz: UInt64 { Handoff.word(7) }
    private static func nanoseconds(ofTicks t: UInt64) -> UInt64 {
        let f = tscHz
        return t / f * 1_000_000_000 + t % f * 1_000_000_000 / f
    }
    static func nanoseconds() -> UInt64 { nanoseconds(ofTicks: arch_rdtsc()) }
    // The LAPIC timer in TSC-deadline mode: one write of an absolute count arms it, a zero disarms it. The LAPIC's registers are at the
    // address the loader read from the MADT (handoff word 8), in the direct map's uncached gigabytes.
    static let timerVector: UInt64 = 32
    private static func lapic(_ reg: UInt64) -> UInt64 { Handoff.word(8) + reg }
    /// This core's LAPIC: enabled, with the timer in TSC-deadline mode on `timerVector`.
    static func startLapic() {
        arch_wrmsr(0x1b, (arch_rdmsr(0x1b) | 0x800) & ~0x400)                  // IA32_APIC_BASE: enabled, xAPIC mode
        arch_mmio_write32(lapic(0x80), 0)                                       // TPR: everything
        arch_mmio_write32(lapic(0xf0), 0x1ff)                                   // SVR: enabled, spurious vector 255
        endedInService &+= endInService()                                       // what the kernel before this one left in service
        if hasTscDeadline {
            arch_mmio_write32(lapic(0x320), UInt32(timerVector) | 2 << 17)     // the timer: TSC-deadline, unmasked
        } else {                                                                  // (QEMU's TCG has none: a one-shot count, measured against the TSC)
            arch_mmio_write32(lapic(0x3e0), 0xb)                                // divide by 1
            if lapicHz == 0 {
                arch_mmio_write32(lapic(0x320), UInt32(timerVector) | 1 << 16)  // masked while it is measured
                arch_mmio_write32(lapic(0x380), 0xffff_ffff)
                let t0 = arch_rdtsc(), span = tscHz / 200
                while arch_rdtsc() &- t0 < span {}
                let left = UInt64(arch_mmio_read32(lapic(0x390)))
                arch_mmio_write32(lapic(0x380), 0)
                lapicHz = (0xffff_ffff - left) * 200
            }
            arch_mmio_write32(lapic(0x320), UInt32(timerVector))                // one-shot, unmasked
        }
    }
    nonisolated(unsafe) private static var lapicHz: UInt64 = 0
    /// How many interrupts `startLapic` found in service and ended, on every core and every start, since this kernel began.
    nonisolated(unsafe) static var endedInService: UInt64 = 0
    /// How many interrupts this core's LAPIC holds in service (the ISR, eight 32-bit registers from 0x100).
    static func inService() -> UInt64 {
        var n: UInt64 = 0, r: UInt64 = 0
        while r < 8 { n &+= UInt64(arch_mmio_read32(lapic(0x100 + r * 0x10)).nonzeroBitCount); r += 1 }
        return n
    }
    /// Ends every interrupt this core's LAPIC holds in service, one end of interrupt each (an EOI ends the highest), and says how many there
    /// were. A kernel entered from inside an interrupt's handler, as a warm boot is when core 0 sees the request at the top of a trap
    /// (src-amd64/WarmStop.swift), starts with that vector still in service, and the LAPIC delivers nothing in its priority class or below:
    /// the timer's vector is below every other the kernel uses, so no tick would ever come. INIT clears an AP's; the boot core's only an EOI does.
    static func endInService() -> UInt64 {
        let n = inService()
        var k: UInt64 = 0
        while k < n { endOfInterrupt(); k += 1 }
        return n
    }
    static var hasTscDeadline: Bool { arch_cpuid_ecx1() & (1 << 24) != 0 }
    static func endOfInterrupt() { arch_mmio_write32(lapic(0xb0), 0) }
    private static func ticks(ofNanoseconds n: UInt64) -> UInt64 {
        let f = tscHz
        return n / 1_000_000_000 * f + n % 1_000_000_000 * f / 1_000_000_000
    }
    static func armTimer(atNanoseconds at: UInt64) {
        if hasTscDeadline { arch_wrmsr(0x6e0, max(ticks(ofNanoseconds: at), 1)); return }
        let now = nanoseconds()
        let delta = at > now ? at - now : 1
        let count = delta / 1_000_000_000 * lapicHz + delta % 1_000_000_000 * lapicHz / 1_000_000_000
        arch_mmio_write32(lapic(0x380), UInt32(truncatingIfNeeded: min(max(count, 1), 0xffff_ffff)))
    }
    /// Lines take IDT vectors 64 to 239 on each core (trap.S has a stub for each); a key is core * 256 + the vector.
    static let lineVectorBase: UInt64 = 64, lineVectorEnd: UInt64 = 240, ioapicBase: UInt64 = 0xfec0_0000
    private static func ioapicWrite(_ index: UInt32, _ value: UInt32) {
        arch_mmio_write32(ioapicBase, index); arch_mmio_write32(ioapicBase + 0x10, value)
    }
    private static func ioapicRead(_ index: UInt32) -> UInt32 { arch_mmio_write32(ioapicBase, index); return arch_mmio_read32(ioapicBase + 0x10) }
    private static func apicId(_ core: Int) -> UInt64 { Handoff.word(16 + UInt64(core)) & 0xff }
    static var wiredKeyIsNumber: Bool { false }
    static func vectorKeys(core: Int) -> (from: UInt64, to: UInt64) {
        guard core >= 0, core < 16 else { return (0, 0) }
        return (UInt64(core) * 256 + lineVectorBase, UInt64(core) * 256 + lineVectorEnd)
    }
    static func lineConfigure(_ number: UInt64, key: UInt64, core: Int, level: Bool, activeLow: Bool) -> Bool {
        guard number < UInt64((ioapicRead(1) >> 16) & 0xff) + 1, key & 0xff >= lineVectorBase, key & 0xff < lineVectorEnd, key >> 8 == UInt64(core) else { return false }
        let n = UInt32(number)
        ioapicWrite(0x11 + 2 * n, UInt32(truncatingIfNeeded: apicId(core)) << 24)                                     // the core's APIC id
        ioapicWrite(0x10 + 2 * n, UInt32(key & 0xff) | (level ? 1 << 15 : 0) | (activeLow ? 1 << 13 : 0) | 1 << 16)   // fixed, physical, masked
        return true
    }
    static func lineMask(_ number: UInt64, key: UInt64, masked: Bool) {
        let n = UInt32(number), v = ioapicRead(0x10 + 2 * n)
        ioapicWrite(0x10 + 2 * n, masked ? v | 1 << 16 : v & ~(1 << 16))
    }
    // MSI and MSI-X (no interrupt remapping): the device writes the vector to the target core's local APIC, address 0xfee00000 with the APIC id in
    // bits 12-19 (physical destination), data the vector (fixed delivery, edge). Nothing to program in the kernel and nothing to undo.
    static var messageReady: Bool { Handoff.isPresent }
    static func messageProgram(requester: UInt64, key: UInt64, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard key >> 8 == UInt64(core), key & 0xff >= lineVectorBase, key & 0xff < lineVectorEnd else { return (.invalid, 0, 0) }
        return (.ok, 0xfee0_0000 | apicId(core) << 12, key & 0xff)
    }
    static func messageRelease(requester: UInt64, key: UInt64) {}
    /// A message vector: the new core's address and vector, which the driver writes into the device. A wired input: masked while its
    /// destination and vector change; a level interrupt the I/O APIC still holds in service (Remote IRR) cannot move then (`busy`). Its mask
    /// stays as it was.
    static func lineMove(_ number: UInt64, message: Bool, key: UInt64, to newKey: UInt64, from: Int, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard core >= 0, core < 16, UInt64(core) < coresOnline, newKey >> 8 == UInt64(core), newKey & 0xff >= lineVectorBase, newKey & 0xff < lineVectorEnd else { return (.invalid, 0, 0) }
        if message { return (.ok, 0xfee0_0000 | apicId(core) << 12, newKey & 0xff) }
        guard number < UInt64((ioapicRead(1) >> 16) & 0xff) + 1 else { return (.invalid, 0, 0) }
        let n = UInt32(number), low = ioapicRead(0x10 + 2 * n)
        ioapicWrite(0x10 + 2 * n, low | 1 << 16)                                                            // masked while it moves
        guard ioapicRead(0x10 + 2 * n) & 1 << 14 == 0 else { ioapicWrite(0x10 + 2 * n, low); return (.busy, 0, 0) }   // Remote IRR: in service
        ioapicWrite(0x11 + 2 * n, UInt32(truncatingIfNeeded: apicId(core)) << 24)
        ioapicWrite(0x10 + 2 * n, low & ~0xff | UInt32(newKey & 0xff))                                     // the new vector, the mask as it was
        return (.ok, 0, 0)
    }
    static func stopTimer() {
        if hasTscDeadline { arch_wrmsr(0x6e0, 0) } else { arch_mmio_write32(lapic(0x380), 0) }
    }

    static var fpWords: Int { 64 }
    static func saveFP(_ area: UInt64) { arch_fp_save(area) }
    static func restoreFP(_ area: UInt64) { arch_fp_restore(area) }
    static func initFP(_ area: UInt64) { Crucible.writeWord(area + 24, 0x1f80) }              // MXCSR: every exception masked
    static var frameWords: Int { 22 }
    private static let wRax = 0, wRdx = 3, wRsi = 4, wRdi = 5, wR8 = 7, wR9 = 8, wR10 = 9, wRip = 17, wCs = 18, wFlags = 19, wRsp = 20, wSs = 21
    /// A thread starts as if its entry had been called: rsp + 8 is 16-aligned at the first instruction (the SysV ABI, which SSE spills rely on).
    static func initFrame(_ frame: UInt64, entry: UInt64, sp: UInt64, arg: UInt64) {
        var i: UInt64 = 0
        while i < 22 { writeWord(frame + i * 8, 0); i += 1 }
        writeWord(frame + UInt64(wRdi) * 8, arg); writeWord(frame + UInt64(wRsp) * 8, sp == 0 ? 0 : sp &- 8); writeWord(frame + UInt64(wRip) * 8, entry)
        writeWord(frame + UInt64(wCs) * 8, 0x2b); writeWord(frame + UInt64(wSs) * 8, 0x23); writeWord(frame + UInt64(wFlags) * 8, 0x202)
    }
    /// cs and ss are the user's, rflags keeps only the arithmetic flags, DF, AC and ID (never IOPL, which would open every port, nor TF or IF
    /// off), and a non-canonical rip, which iretq would fault on in the kernel, becomes 0 (a fault in user mode).
    static func confineToUser(_ frame: UInt64) {
        writeWord(frame + UInt64(wCs) * 8, 0x2b); writeWord(frame + UInt64(wSs) * 8, 0x23)
        writeWord(frame + UInt64(wFlags) * 8, readWord(frame + UInt64(wFlags) * 8) & 0x24_0cd5 | 0x202)
        if readWord(frame + UInt64(wRip) * 8) >= 1 << 47 { writeWord(frame + UInt64(wRip) * 8, 0) }
    }
    // (A table in a static array would allocate: the registers are named by a switch.)
    private static func resultWord(_ index: Int) -> UInt64 {
        switch index { case 0: return 0; case 1: return 5; case 2: return 4; case 3: return 3; default: return 7 }
    }
    static func setResult(_ frame: UInt64, _ index: Int, _ value: UInt64) { writeWord(frame + resultWord(index) * 8, value) }
    static func result(_ frame: UInt64, _ index: Int) -> UInt64 { readWord(frame + resultWord(index) * 8) }
    static func callNumber(_ frame: UInt64) -> UInt64 { readWord(frame + UInt64(wRax) * 8) }
    private static func argumentWord(_ index: Int) -> UInt64 {
        switch index { case 0: return 5; case 1: return 4; case 2: return 3; case 3: return 9; case 4: return 7; default: return 8 }
    }
    static func argument(_ frame: UInt64, _ index: Int) -> UInt64 { readWord(frame + argumentWord(index) * 8) }
    static func programCounter(_ frame: UInt64) -> UInt64 { readWord(frame + UInt64(wRip) * 8) }
    static func setProgramCounter(_ frame: UInt64, _ value: UInt64) { writeWord(frame + UInt64(wRip) * 8, value) }
    static func stackPointer(_ frame: UInt64) -> UInt64 { readWord(frame + UInt64(wRsp) * 8) }
    static func setStackPointer(_ frame: UInt64, _ value: UInt64) { writeWord(frame + UInt64(wRsp) * 8, value) }
    static func setFirstArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + UInt64(wRdi) * 8, value) }
    static func setSecondArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + UInt64(wRsi) * 8, value) }
    static func firmware(_ fn: UInt64, _ a1: UInt64, _ a2: UInt64) -> (status: Status, value: UInt64) {
        switch fn {
        case 0: return Handoff.isPresent ? (.ok, Handoff.word(14)) : (.unsupported, 0)               // the RSDP: the kernel parses no ACPI
        case 1: arch_outb(0xCF9, 0x06); return (.ok, 0)                                              // the reset control register: a hard reset
        case 3: warmBootRequest(a1)
        case 2:
            guard Handoff.isPresent, Handoff.word(40) != 0, Handoff.word(40) < 0x10000 else { return (.unsupported, 0) }
            arch_outw(UInt16(truncatingIfNeeded: Handoff.word(40)), UInt16(truncatingIfNeeded: Handoff.word(41)))     // PM1a control: SLP_TYPa and SLP_EN
            return (.ok, 0)
        default: return (.invalid, 0)
        }
    }
    static func setThirdArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + UInt64(wRdx) * 8, value) }
    static func restartCall(_ frame: UInt64) { writeWord(frame + UInt64(wRip) * 8, readWord(frame + UInt64(wRip) * 8) &- 2) }     // `syscall` is two bytes
    /// The caches are coherent with every other agent, but a reset (INIT, a platform reset) drops them without writing back: `clflush` over the lines,
    /// then `mfence`.
    static func cleanToMemory(_ address: UInt64, _ length: UInt64) { arch_clflush_range(address, length) }
}

func fatalHalt() -> Never { arch_halt() }

// MARK: I/O ports (core/IoPorts.swift): each core's TSS bitmap opened on the ranges of the domain whose thread it runs
extension Crucible {
    static var hasPorts: Bool { true }
    /// The console's UART (the handoff's, COM1 on a PC), which only the kernel drives.
    static var consolePort: UInt64 { Handoff.isPresent ? Handoff.word(1) : 0x3f8 }
    private static let ioOpen: UInt64 = 104, ioClosed: UInt64 = 0xffff, ioWords: UInt64 = 1024
    // A core's state (arch_ioport_state): word 0 the slot of the domain it runs (0: none), 1 the version its bitmap holds, 2 and 3 the bitmap's
    // words [first, end) left open by it.
    private static func setMapBase(_ tss: UInt64, _ v: UInt64) { writeWord(tss + 96, readWord(tss + 96) & 0x0000_ffff_ffff_ffff | v << 48) }

    /// The thread about to run belongs to a domain whose record word `slot` names its ranges frame (`IoPorts.slot`; 0: no domain, kernel
    /// work or idle). The core keeps the slot, so a refresh finds a frame the domain was given after the switch. The bitmap is rewritten only when it holds another
    /// version: the words the last one opened are closed, the new ranges opened. A frame being written (odd sequence) is waited for; its
    /// writer holds it for a bounded copy.
    static func loadPorts(_ slot: UInt64) {
        let core = UInt64(currentCore)
        let st = arch_ioport_state(core), tss = arch_tss(core)
        writeWord(st, slot)
        let frame = slot == 0 ? 0 : unsafe NativeWorld.load(pointer(slot), .acquire)
        guard frame != 0 else { setMapBase(tss, ioClosed); return }
        var ranges = InlineArray<16, UInt64>(repeating: 0)
        var n: UInt64 = 0, version: UInt64 = 0
        while true {
            let s1 = unsafe NativeWorld.load(pointer(frame), .acquire)
            if s1 & 1 != 0 { arch_pause(); continue }
            version = readWord(frame + 24)
            n = Swift.min(readWord(frame + 8), 16)
            var i: UInt64 = 0
            while i < n { ranges[Int(i)] = readWord(frame + (4 + i * 2) * 8); i += 1 }
            if unsafe NativeWorld.load(pointer(frame), .acquire) == s1 { break }
        }
        guard n != 0 else { setMapBase(tss, ioClosed); return }
        if version == readWord(st + 8) { setMapBase(tss, ioOpen); return }
        let map = tss + ioOpen
        var w = readWord(st + 16)
        while w < readWord(st + 24), w < ioWords { writeWord(map + w * 8, ~0); w += 1 }
        var lo = ioWords, hi: UInt64 = 0, i: UInt64 = 0
        while i < n {
            let base = ranges[Int(i)] & 0xffff_ffff, end = Swift.min(base + (ranges[Int(i)] >> 32), 65536)
            var p = base
            while p < end {
                let bit = p & 63, take = Swift.min(64 - bit, end - p)
                let mask: UInt64 = take == 64 ? ~0 : ((1 << take) - 1) << bit
                writeWord(map + (p >> 6) * 8, readWord(map + (p >> 6) * 8) & ~mask)
                p += take
            }
            if base < end { lo = Swift.min(lo, base >> 6); hi = Swift.max(hi, (end + 63) >> 6) }
            i += 1
        }
        writeWord(st + 16, lo); writeWord(st + 24, hi); writeWord(st + 8, version)
        setMapBase(tss, ioOpen)
    }
    /// This core loads its domain's ports again (a change to them; the shootdown IPI's work).
    static func refreshPorts() {
        let cur = readWord(arch_ioport_state(UInt64(currentCore)))
        if cur != 0 { loadPorts(cur) }
    }
    /// A domain's ranges changed: this core and every other load their ports again before this returns.
    static func portsChanged() { refreshPorts(); askEveryOtherCore() }
}
