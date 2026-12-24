// [BM] The other cores, amd64: the boot core copies arch/amd64/ap.S's trampoline into three frames below 1 MiB (the SIPI's page, then a
// page-table root and one table of 1 GiB identity pages for the trampoline's long-mode step), sends INIT and two SIPIs to each core in
// turn and waits for it to say it is up. Every core then runs `ap_main` on its own stack. Also the inter-processor interrupts: the kick
// (wake an idle core) and the TLB shootdown (every other core drops its translations, and the sender waits until each says it has).
import KernelC

/// One page of words every core reads and writes, found by `smpBase` (allocated at boot, zeroed): the multi-core test's flags and
/// each core's frame, and the shootdown's request and done counters, per core.
nonisolated(unsafe) var smpBase: UInt64 = 0
enum Smp {
    static let go: UInt64 = 0, done: UInt64 = 1, exited: UInt64 = 2, timers: UInt64 = 3, reported: UInt64 = 4, online: UInt64 = 5
    static let cores: UInt64 = 7                                            // how many cores, from core 0, run threads while `go` is 1
    static let warmRequest: UInt64 = 6, warmHalted: UInt64 = 64            // warmHalted + core: 1 once that core is parked for a warm boot
    static let frames: UInt64 = 8, flushRequests: UInt64 = 24, flushDone: UInt64 = 40
    static func at(_ word: UInt64) -> UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(bitPattern: UInt(smpBase + word * 8))! }
    static func load(_ word: UInt64) -> UInt64 { unsafe NativeWorld.load(at(word), .acquire) }
    static func store(_ word: UInt64, _ v: UInt64) { unsafe NativeWorld.store(at(word), v, .release) }
    static func add(_ word: UInt64, _ v: UInt64) -> UInt64 { unsafe NativeWorld.fetchAdd(at(word), v, .acqRel) }
}

private let apGdtr: UInt64 = 0x08, apProtectedFar: UInt64 = 0x10, apLongFar: UInt64 = 0x18, apCr3: UInt64 = 0x20
private let apStack: UInt64 = 0x28, apEntry: UInt64 = 0x30, apCore: UInt64 = 0x38, apGdt: UInt64 = 0x40

/// The boot core, once, after the frame table: starts every other core the loader listed. Returns how many cores are up (the boot core included).
func startCores() -> UInt64 {
    guard smpBase == 0, let page = FrameTable.alloc() else { return 1 }
    smpBase = page
    let total = coreCount()
    guard total > 1 else { return 1 }
    guard let tramp = FrameTable.allocRun(3, below: 0x10_0000) else {
        console { putsRaw("athanor: no frames below 1 MiB for the cores' first instructions\n") }
        return 1
    }
    let pml4 = tramp + 0x1000, pdpt = tramp + 0x2000
    // The page: the blob, patched; the tables: a root pointing at a copy of the boot core's table of 1 GiB pages.
    let start = arch_ap_blob_start(), bytes = arch_ap_blob_end() &- start
    var i: UInt64 = 0
    while i < bytes { Crucible.writeWord(tramp + i, Crucible.readWord(start + i)); i += 8 }
    Crucible.writeWord(tramp + apGdtr, UInt64(31) | (tramp + apGdt) << 16)                                  // limit 31, base
    Crucible.writeWord(tramp + apProtectedFar, (tramp + arch_ap_protected_offset()) & 0xffff_ffff | UInt64(0x18) << 32)
    Crucible.writeWord(tramp + apLongFar, (tramp + arch_ap_long_offset()) & 0xffff_ffff | UInt64(0x08) << 32)
    Crucible.writeWord(tramp + apCr3, pml4)
    Crucible.writeWord(tramp + apEntry, arch_ap_entry())
    Crucible.writeWord(pml4, pdpt | 3)
    let boot = arch_boot_pdpt()
    i = 0
    while i < 512 { Crucible.writeWord(pdpt + i * 8, Crucible.readWord(boot + i * 8)); i += 1 }
    Crucible.writeWord(pdpt, 0x83)                                          // GiB 0 identity, executable, whatever mapDirect made of it: the trampoline runs there
    Crucible.startLapic()
    var core: UInt64 = 1
    while core < total {
        Crucible.writeWord(tramp + apStack, arch_apstack_top(core))
        Crucible.writeWord(tramp + apCore, core)
        let apic = loaderWord(16 + core)
        let before = Smp.load(Smp.online)
        Crucible.sendIpi(apic: apic, low: 0x4500)                                                            // INIT, level assert
        Crucible.stall(microseconds: 10_000)
        Crucible.sendIpi(apic: apic, low: 0x4600 | tramp >> 12)                                             // SIPI
        Crucible.stall(microseconds: 200)
        if Smp.load(Smp.online) == before { Crucible.sendIpi(apic: apic, low: 0x4600 | tramp >> 12) }       // the second, if it was missed
        var spins: UInt64 = 0
        while Smp.load(Smp.online) == before, spins < 2_000 { Crucible.stall(microseconds: 1_000); spins += 1 }
        if Smp.load(Smp.online) == before { break }                                                          // this one did not come up
        core += 1
    }
    var c: UInt64 = 0
    while c < 3 { FrameTable.free(tramp + c * 0x1000); c += 1 }
    return core
}

/// A started core, on its own stack, with its tables, GDT and `syscall` set up (ap_entry): the LAPIC, say so, and wait for work.
@_cdecl("ap_main")
public func apMain(_ core: UInt64) {
    Crucible.startLapic()
    _ = Smp.add(Smp.online, 1)
    secondaryLoop(core)
}
