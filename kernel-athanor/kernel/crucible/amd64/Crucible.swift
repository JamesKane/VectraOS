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
        pa | present | userBit | 0x60 | (access.canWrite ? writableBit : 0) | (access.canExec ? 0 : nx)      // accessed and dirty set: the walker never writes them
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

    /// Every core that may hold the page's translation drops it (one core for now: the shootdown IPI comes with the other cores).
    private static func shootdown(_ va: UInt64) { arch_invlpg(va) }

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
                        let pt = e2 & addressMask
                        var k: UInt64 = 0
                        while k < 512 { let e3 = readWord(pt + k * 8); if e3 & present != 0 { release(e3 & addressMask) }; k += 1 }
                        release(pt)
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
    static func activateBoot() { arch_set_cr3(arch_boot_pml4()) }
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
    static var currentCore: Int { 0 }                       // one core until the others start (slice 7)
    static func kick(_ core: Int) {}

    // Time: the TSC, in nanoseconds at the rate the loader measured (handoff word 7). Two parts: a count times 10^9 does not fit 64 bits.
    private static var tscHz: UInt64 { Handoff.word(7) }
    private static func nanoseconds(ofTicks t: UInt64) -> UInt64 {
        let f = tscHz
        return t / f * 1_000_000_000 + t % f * 1_000_000_000 / f
    }
    static func nanoseconds() -> UInt64 { nanoseconds(ofTicks: arch_rdtsc()) }
    static func armTimer(atNanoseconds at: UInt64) { fatalHalt() }          // slice 5: the LAPIC
    static func stopTimer() {}

    static var frameWords: Int { 22 }
    private static let wRax = 0, wRdx = 3, wRsi = 4, wRdi = 5, wR8 = 7, wR9 = 8, wR10 = 9, wRip = 17, wCs = 18, wFlags = 19, wRsp = 20, wSs = 21
    static func initFrame(_ frame: UInt64, entry: UInt64, sp: UInt64, arg: UInt64) {
        var i: UInt64 = 0
        while i < 22 { writeWord(frame + i * 8, 0); i += 1 }
        writeWord(frame + UInt64(wRdi) * 8, arg); writeWord(frame + UInt64(wRsp) * 8, sp); writeWord(frame + UInt64(wRip) * 8, entry)
        writeWord(frame + UInt64(wCs) * 8, 0x2b); writeWord(frame + UInt64(wSs) * 8, 0x23); writeWord(frame + UInt64(wFlags) * 8, 0x202)
    }
    // (A table in a static array would allocate: the registers are named by a switch.)
    private static func resultWord(_ index: Int) -> UInt64 {
        switch index { case 0: return 0; case 1: return 5; case 2: return 4; case 3: return 3; default: return 7 }
    }
    static func setResult(_ frame: UInt64, _ index: Int, _ value: UInt64) { writeWord(frame + resultWord(index) * 8, value) }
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
    static func restartCall(_ frame: UInt64) { writeWord(frame + UInt64(wRip) * 8, readWord(frame + UInt64(wRip) * 8) &- 2) }     // `syscall` is two bytes
}

func fatalHalt() -> Never { arch_halt() }
