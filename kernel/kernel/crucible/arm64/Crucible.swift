// [BM] The arm64 Crucible, as far as the core uses it today (core/CrucibleSurface.swift). Memory is mapped one to one,
// so a physical address is read through a pointer. The harness files beside it (kernel/src) still call the arch_*
// functions directly: each moves behind this enum in the slice that rewrites it.
import KernelC

enum Crucible: CrucibleSurface, CrucibleTranslation, CrucibleCpu, CrucibleContext {
    static var ramBase: UInt64 { arch_layout_base() }   // the kernel's layout; RAM below it is the frame table's like any other
    static var relativeRelocation: UInt64 { 1027 }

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

    // The direct map (core/DirectMap.swift). The boot table (start.S) maps GiB 0, whose devices the kernel drives, and the kernel's own GiB; every other
    // RAM the loader left, and bootfs, is mapped from the range table. Tables below the 1 GiB level come from a pool in .bss.
    nonisolated(unsafe) private static var tables = DirectMap.Tables(root: 0, pool: 0, poolPages: 0, format: .aarch64)
    private static let gib: UInt64 = 1 << 30

    private static func direct(_ base: UInt64, _ size: UInt64, _ kind: DirectMap.Kind) -> Bool {
        if unsafe tables.root == 0 { unsafe tables = DirectMap.Tables(root: arch_l1_table(), pool: arch_dmap_pool(), poolPages: 64, format: .aarch64) }
        return unsafe DirectMap.map(&tables, base, size, kind)
    }
    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> Bool { direct(base, size, .ram(writable: writable)) }
    /// Registers the kernel reads itself, outside GiB 0. False where RAM is mapped.
    static func mapRegisters(_ base: UInt64, _ size: UInt64) -> Bool { direct(base, size, .device) }
    static func dropTranslations() { arch_tlb_flush_all() }
}

// MARK: translation (the user half of the page tables), 4 KiB granule, 39-bit addresses, one TTBR0 per domain.
// Until the kernel moves to the higher half (slice 2b) it runs identity-mapped under TTBR0, so a domain's level-1 table starts as a
// copy of the boot table's first 128 entries (the device blocks, the kernel's RAM, the direct map) and user mappings live in
// entries 128 to 511: user space is [128 GiB, 512 GiB) for now. A root is the table's physical address with its ASID in bits 48
// to 63; that is what TTBR0 takes. core/AddressSpaceIds.swift gives the ASIDs out and says why one can be used again.
extension Crucible {
    static var userBase: UInt64 { 128 * gib }
    static var userLimit: UInt64 { 512 * gib }
    nonisolated(unsafe) private static var ids = AddressSpaceIds()
    private static var idRecord: UnsafeMutableRawPointer { unsafe withUnsafeMutablePointer(to: &ids) { unsafe UnsafeMutableRawPointer($0) } }
    /// Set by a core whose ASIDs are 8 bits wide, before it is counted as online (`kernelMain`): then every core uses only those.
    nonisolated(unsafe) static var narrowIds = false
    static func takeId() -> UInt64? { unsafe AddressSpaceIds.take(idRecord, limit: narrowIds ? 256 : AddressSpaceIds.capacity) }

    private static let addressMask: UInt64 = 0x0000_ffff_ffff_f000
    private static func table(_ root: UInt64) -> UInt64 { root & addressMask }

    static func newRoot(tableFrame: () -> UInt64?) -> UInt64? {
        guard let asid = takeId() else { return nil }
        guard let frame = tableFrame() else { unsafe AddressSpaceIds.giveBack(idRecord, asid); return nil }
        let boot = arch_l1_table()
        var i: UInt64 = 0
        while i < 128 { writeWord(frame + i * 8, readWord(boot + i * 8)); i += 1 }    // the kernel's own mappings
        return frame | asid << 48
    }

    /// The physical address of the level-3 entry for `va`, creating the tables on the way when `tableFrame` is given.
    private static func slot(_ root: UInt64, _ va: UInt64, create: Bool, frame: () -> UInt64?) -> UInt64? {
        guard va >= userBase, va < userLimit else { return nil }
        var t = table(root)
        var shift: UInt64 = 30
        while shift > 12 {
            let at = t + ((va >> shift) & 0x1ff) * 8
            var e = readWord(at)
            if e & 3 != 3 {
                guard create, e == 0, let next = frame() else { return nil }
                e = next | 3
                writeWord(at, e)
            }
            t = e & addressMask
            shift -= 9
        }
        return t + ((va >> 12) & 0x1ff) * 8
    }

    /// A page the kernel keeps off, a window's or uncached RAM's, in a bit the walker ignores: `translate` says so.
    private static let windowBit: UInt64 = 1 << 55
    private static func descriptor(_ pa: UInt64, _ access: Access) -> UInt64 {
        let ap: UInt64 = access.canWrite ? 1 << 6 : 3 << 6                   // EL0 read/write, or read-only for both
        if access.isDevice {                                                    // never executable: attr 0 Device-nGnRnE, 2 Normal non-cacheable, 1 Normal write-back
            let type: UInt64 = access.windowType == Access.cachedWindow ? 1 << 2 | 3 << 8 : access.windowType == Access.writeCombine ? 2 << 2 | 2 << 8 : 2 << 8
            return pa | 3 | ap | type | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54) | windowBit
        }
        if access.isUncachedMemory { return pa | 3 | (2 << 2) | ap | (2 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54) | windowBit }
        return pa | 3 | (1 << 2) | ap | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (access.canExec ? 0 : 1 << 54)   // normal, inner-shareable, AF, nG, never PXN-executable, UXN unless exec
    }

    private static func invalidate(_ root: UInt64, _ va: UInt64) { arch_tlbi_va((va >> 12) | (root >> 48) << 48) }

    static func map(_ root: UInt64, _ va: UInt64, _ pa: UInt64, _ access: Access, tableFrame: () -> UInt64?) -> Bool {
        guard va & 4095 == 0, pa & 4095 == 0, let s = slot(root, va, create: true, frame: tableFrame), readWord(s) == 0 else { return false }
        writeWord(s, descriptor(pa, access))
        arch_dsb_ishst()
        return true
    }

    static func unmap(_ root: UInt64, _ va: UInt64) -> UInt64? {
        guard let s = slot(root, va, create: false, frame: { nil }), readWord(s) & 3 == 3 else { return nil }
        let pa = readWord(s) & addressMask
        writeWord(s, 0)
        invalidate(root, va)
        return pa
    }

    static func protect(_ root: UInt64, _ va: UInt64, _ access: Access) -> Bool {
        guard let s = slot(root, va, create: false, frame: { nil }), readWord(s) & 3 == 3 else { return false }
        writeWord(s, descriptor(readWord(s) & addressMask, access))
        invalidate(root, va)
        return true
    }

    static func settle() {}                                                             // `invalidate` reached every core, and waited
    static func hole(_ root: UInt64, _ va: UInt64) -> UInt64 {
        guard va >= userBase, va < userLimit else { return 4096 }
        var t = table(root), shift: UInt64 = 30
        while shift > 12 {
            let e = readWord(t + ((va >> shift) & 0x1ff) * 8)
            if e & 3 != 3 { return 1 << shift }
            t = e & addressMask
            shift -= 9
        }
        return readWord(t + ((va >> 12) & 0x1ff) * 8) & 3 == 3 ? 0 : 4096
    }

    static func translate(_ root: UInt64, _ va: UInt64) -> (pa: UInt64, access: Access)? {
        guard let s = slot(root, va & ~4095, create: false, frame: { nil }) else { return nil }
        let e = readWord(s)
        guard e & 3 == 3 else { return nil }
        let bits: UInt8 = 1 | (e & (1 << 7) == 0 ? 2 : 0) | (e & (1 << 54) == 0 ? 4 : 0) | (e & windowBit != 0 ? 8 : 0)
        return ((e & addressMask) + (va & 4095), Access(bits: bits))
    }

    /// The tables go after the flush too: a core's cached walk may still name them until then.
    static func destroyRoot(_ root: UInt64, release: (UInt64) -> Void) {
        let l1 = table(root), asid = root >> 48
        unsafe AddressSpaceIds.retire(idRecord, asid, flush: { arch_tlb_flush_asid(asid) }, release: {
            var i: UInt64 = 128
            while i < 512 {
                let e1 = readWord(l1 + i * 8)
                if e1 & 3 == 3 {
                    let l2 = e1 & addressMask
                    var j: UInt64 = 0
                    while j < 512 {
                        let e2 = readWord(l2 + j * 8)
                        if e2 & 3 == 3 { release(e2 & addressMask) }
                        j += 1
                    }
                    release(l2)
                }
                i += 1
            }
            release(l1)
        })
    }

    /// Makes `root` the user address space of this core (TTBR0, with its ASID).
    static func activate(_ root: UInt64) { arch_set_ttbr0(root) }
    /// Back to the boot table (ASID 0).
    static func activateBoot() { arch_set_ttbr0(arch_l1_table()) }
    static func consoleWrite(_ a: UInt64, _ count: UInt64) {
        console {
            var i: UInt64 = 0
            while i < count { putc(UInt8(truncatingIfNeeded: readWord((a + i) & ~7) >> (((a + i) & 7) * 8))); i += 1 }
        }
    }
}

// MARK: cores and context. A frame is the trap's saved state: x0 to x30, sp, elr, spsr (34 words; x0 is argument 0 and the status).
extension Crucible {
    static var coreCount: Int { Int(coresOnline) }
    static var currentCore: Int { Int(arch_core_index()) }
    /// Arm's small designs, by MIDR_EL1's implementer and part: Cortex-A53, A55, A510 and A520. Any other is taken for a fast one.
    static var isSlowCore: Bool {
        let midr = arch_midr(), part = midr >> 4 & 0xfff
        return midr >> 24 & 0xff == 0x41 && (part == 0xd03 || part == 0xd05 || part == 0xd46 || part == 0xd80)
    }
    static func kick(_ core: Int) { athanor_kick(UInt64(core)) }

    // Time: the virtual counter, in nanoseconds (the product is done in two parts: a counter times 10^9 does not fit 64, and the kernel has no 128-bit divide).
    private static func nanoseconds(ofTicks t: UInt64) -> UInt64 {
        let f = arch_cntfrq()                                           // whole seconds first: the remainder times 10^9 fits 64 bits for any real frequency
        if f == 1_000_000_000 { return t }                              // Armv8.6 and later: the count is nanoseconds, and nothing is divided
        return t / f * 1_000_000_000 + t % f * 1_000_000_000 / f
    }
    static func nanoseconds() -> UInt64 { nanoseconds(ofTicks: arch_cntvct()) }
    static func counter() -> UInt64 { arch_cntvct() }
    static func armTimer(atNanoseconds at: UInt64) { arch_timer_arm(Deadlines.count(atNanoseconds: at, hz: arch_cntfrq())) }
    static func stopTimer() { arch_timer_stop() }
    // Interrupts: a wired line's key is its SPI id; a message line's 1024 + its ITS event (kernel/src/Its.swift), the same on every core.
    static var wiredKeyIsNumber: Bool { true }
    static func vectorKeys(core: Int) -> (from: UInt64, to: UInt64) { (1024, 1024 + itsEvents) }
    static func lineConfigure(_ number: UInt64, key: UInt64, core: Int, level: Bool, activeLow: Bool) -> Bool {
        guard number >= 32, number < 1020, key == number, core >= 0, UInt64(core) < coresOnline else { return false }
        let d = gicd()
        arch_mmio_write32(d + 0x180 + (number / 32) * 4, 1 << UInt32(number % 32))                                  // ICENABLER: off while it is set up
        guard gicdSettled() else { return false }
        arch_mmio_write32(d + 0x80 + (number / 32) * 4, arch_mmio_read32(d + 0x80 + (number / 32) * 4) | 1 << UInt32(number % 32))   // IGROUPR: group 1
        let cfg = d + 0xc00 + (number / 16) * 4, shift = UInt32(number % 16) * 2 + 1
        arch_mmio_write32(cfg, level ? arch_mmio_read32(cfg) & ~(1 << shift) : arch_mmio_read32(cfg) | 1 << shift)   // ICFGR: bit 1 edge
        let prio = d + 0x400 + (number & ~3), pshift = UInt32(number % 4) * 8
        arch_mmio_write32(prio, (arch_mmio_read32(prio) & ~(0xff << pshift)) | 0x80 << pshift)
        let route = mpidrOf(UInt64(core))
        arch_mmio_write32(d + 0x6000 + number * 8, UInt32(truncatingIfNeeded: route & 0xff_ffff))                    // IROUTER: the core
        arch_mmio_write32(d + 0x6000 + number * 8 + 4, UInt32(truncatingIfNeeded: (route >> 32) & 0xff))
        return true
    }
    static func lineMask(_ number: UInt64, key: UInt64, masked: Bool) {
        guard number >= 32, number < 1020 else { return }
        arch_mmio_write32(gicd() + (masked ? 0x180 : 0x100) + (number / 32) * 4, 1 << UInt32(number % 32))
        if masked { _ = gicdSettled() }                                                                      // off once this returns
    }
    static var messageReady: Bool { itsReady }
    static func messageProgram(requester: UInt64, key: UInt64, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard let id = MessageIds.deviceId(requester) else { return (.unsupported, 0, 0) }      // the IORT maps it to no ITS of ours
        return itsMap(deviceId: id, key: key, core: core)
    }
    static func messageRelease(requester: UInt64, key: UInt64) { if let id = MessageIds.deviceId(requester) { itsUnmap(deviceId: id, key: key) } }
    /// An LPI: the ITS moves the event to the core's collection (the device writes what it wrote). An SPI: off while IROUTER changes (and the
    /// distributor has taken that in, RWP), then back on only if it was on: a line the kernel took stays masked until it is acknowledged.
    static func lineMove(_ number: UInt64, message: Bool, key: UInt64, to newKey: UInt64, from: Int, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard core >= 0, UInt64(core) < coresOnline, newKey == key else { return (.invalid, 0, 0) }
        if message {
            guard let id = MessageIds.deviceId(number) else { return (.unsupported, 0, 0) }
            return itsMove(deviceId: id, key: key, from: from, core: core)
        }
        guard number >= 32, number < 1020 else { return (.invalid, 0, 0) }
        let d = gicd(), reg = (number / 32) * 4, bit: UInt32 = 1 << UInt32(number % 32)
        let enabled = arch_mmio_read32(d + 0x100 + reg) & bit != 0                                          // ISENABLER
        arch_mmio_write32(d + 0x180 + reg, bit)                                                              // ICENABLER
        guard gicdSettled() else {                                                                          // not moved, and on again if it was
            if enabled { arch_mmio_write32(d + 0x100 + reg, bit) }
            return (.busy, 0, 0)
        }
        let route = mpidrOf(UInt64(core))
        arch_mmio_write32(d + 0x6000 + number * 8, UInt32(truncatingIfNeeded: route & 0xff_ffff))            // IROUTER: the core
        arch_mmio_write32(d + 0x6000 + number * 8 + 4, UInt32(truncatingIfNeeded: (route >> 32) & 0xff))
        if enabled { arch_mmio_write32(d + 0x100 + reg, bit) }
        return (.ok, 0, 0)
    }
    static func relax() {}
    // What the cores' caches ask for when code was written, from CTR_EL0. The cores may differ (big and little ones), and a page made executable
    // may run on any, so each core says as it starts what IT lacks, and a flag once set stays: what is done is right for every one of them.
    //   IDC (bit 28) on every core: instruction fetch sees what is in the data caches; no clean, a barrier alone.
    //   DIC (bit 29) on every core: it sees every store; no invalidation either.
    //   L1Ip (bits 14, 15) 3, PIPT, on every core: a line is found by its physical address, so an invalidation through the kernel's own mapping
    //   reaches what was fetched through a program's. With any other policy a line fetched through another address could be missed, and only the
    //   invalidation of everything is sure to reach it.
    //   IminLine, DminLine (bits 0-3, 16-19): with lines of less than 64 bytes on any core the data is cleaned by the word, and everything is
    //   invalidated.
    nonisolated(unsafe) static var codeCleans = false, codeInvalidates = false, codeAliases = false, codeShortLines = false
    static func noteCaches() {
        let c = arch_ctr()
        if c >> 28 & 1 == 0 { unsafe codeCleans = true }
        if c >> 29 & 1 == 0 { unsafe codeInvalidates = true }
        if c >> 14 & 3 != 3 { unsafe codeAliases = true }
        if c & 15 < 4 || c >> 16 & 15 < 4 { unsafe codeShortLines = true }
    }
    static func dropCached(_ physical: UInt64) { arch_dc_cvac(physical, 4096); arch_dc_ivac(physical, 4096) }
    static func cleanCode(_ physical: UInt64) {
        if unsafe codeCleans { arch_clean_code(physical, physical + 4096, unsafe codeShortLines ? 4 : 64) }
    }
    /// One page's lines by address; for more, or where that isn't sure, one invalidation of everything, on every core (inner shareable).
    static func syncCode(only: UInt64) {
        arch_code_barrier()                                                                // the stores, or the cleans, are done
        if unsafe codeInvalidates {
            if only == 0 || (unsafe codeAliases) || (unsafe codeShortLines) { arch_invalidate_code_all() }
            else { arch_invalidate_code(only, only + 4096, 64) }
        }
        arch_code_barrier()
    }
    static var counterHz: UInt64 { arch_cntfrq() }
    static var counterKind: UInt64 { 1 }
    // The random source (core/Random.swift): RNDR where ID_AA64ISAR0_EL1 says FEAT_RNG.
    static var randomState: UInt64 { arch_random_state() }
    static var hardwareRandomKind: UInt64 { arch_isar0() >> 60 & 0xf != 0 ? 3 : 0 }
    static func hardwareRandom() -> UInt64? {
        guard hardwareRandomKind != 0 else { return nil }
        var v: UInt64 = 0
        let got = withUnsafeMutablePointer(to: &v) { p in unsafe arch_rndr(p) }
        return got != 0 ? v : nil
    }
    static func setThreadPointer(_ value: UInt64) { arch_set_tpidr_el0(value) }

    static var fpWords: Int { 66 }
    static func saveFP(_ area: UInt64) { arch_fp_save(area) }
    static func restoreFP(_ area: UInt64) { arch_fp_restore(area) }
    static func initFP(_ area: UInt64) {}                                                    // zero: FPCR and FPSR clear
    static var frameWords: Int { 34 }
    static func initFrame(_ frame: UInt64, entry: UInt64, sp: UInt64, arg: UInt64) {
        var i: UInt64 = 0
        while i < 34 { writeWord(frame + i * 8, 0); i += 1 }
        writeWord(frame, arg); writeWord(frame + 31 * 8, sp); writeWord(frame + 32 * 8, entry)
        writeWord(frame + 33 * 8, 0)                           // spsr: EL0t, interrupts on
    }
    /// spsr keeps the flags (NZCV) alone: EL0t, interrupts on. Any elr is safe: one EL0 cannot run faults at EL0.
    static func confineToUser(_ frame: UInt64) { writeWord(frame + 33 * 8, readWord(frame + 33 * 8) & 0xf000_0000) }
    static func setResult(_ frame: UInt64, _ index: Int, _ value: UInt64) { writeWord(frame + UInt64(index) * 8, value) }
    static func result(_ frame: UInt64, _ index: Int) -> UInt64 { readWord(frame + UInt64(index) * 8) }
    static func callNumber(_ frame: UInt64) -> UInt64 { readWord(frame + 8 * 8) }
    static func argument(_ frame: UInt64, _ index: Int) -> UInt64 { readWord(frame + UInt64(index) * 8) }
    static func programCounter(_ frame: UInt64) -> UInt64 { readWord(frame + 32 * 8) }
    static func setProgramCounter(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 32 * 8, value) }
    static func stackPointer(_ frame: UInt64) -> UInt64 { readWord(frame + 31 * 8) }
    static func setStackPointer(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 31 * 8, value) }
    static func setFirstArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame, value) }
    static func setSecondArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 8, value) }
    static func firmware(_ fn: UInt64, _ a1: UInt64, _ a2: UInt64) -> (status: Status, value: UInt64) {
        let id: UInt64 = fn == 0 ? 0x8400_0000 : (fn == 1 ? 0x8400_0009 : 0x8400_0008)             // PSCI_VERSION, SYSTEM_RESET, SYSTEM_OFF
        if fn == 3 { warmBootRequest(a1) }
        guard fn <= 2 else { return (.invalid, 0) }
        let r = arch_psci_call(id, 0, 0)
        return r < 0 ? (.unsupported, 0) : (.ok, UInt64(bitPattern: r))
    }
    static func setThirdArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 16, value) }
    static func setFourthArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 24, value) }
    /// Makes a thread blocked in a call issue it again when it next runs (the instruction before the saved pc is the `svc`; arguments are intact).
    static func restartCall(_ frame: UInt64) { writeWord(frame + 32 * 8, readWord(frame + 32 * 8) &- 4) }
    /// `dc cvac` over the lines, then `dsb sy`.
    static func cleanToMemory(_ address: UInt64, _ length: UInt64) { arch_dc_cvac(address, length) }
}

// MARK: I/O ports (core/IoPorts.swift): none on arm64 (lease op 18 answers `unsupported`).
extension Crucible {
    static var hasPorts: Bool { false }
    static var consolePort: UInt64 { 0 }
    static func loadPorts(_ slot: UInt64) {}
    static func portsChanged() {}
}
