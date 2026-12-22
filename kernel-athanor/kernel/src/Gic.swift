// [BM] Milestone 7: a core's wake by a GICv3 SGI instead of `wfe`/`sev`, to measure what the S3 cross-core call pays for waking.
// No interrupt is ever TAKEN: PSTATE.I stays set; an idle core sleeps in `wfi` (a pending interrupt wakes it even when masked), then reads
// ICC_IAR1 to acknowledge. So there is no vector, no handler and no state to save: the wake is the whole of the mechanism under test.
// GIC addresses come from the handoff (words 8, 9: GICD, the redistributor range); QEMU virt's otherwise.
import KernelC

let gicReadyAddress: UInt64 = kdata + 0xD060     // cores whose CPU interface is up (their self-SGI test passed)
let wakeAddress: UInt64 = kdata + 0xD068         // how a core is woken: 0 wfe/sev, 1 GIC SGI, 2 wfe/sev for cores 0 and 1 while every other core sleeps in wfi (set by the run)

func gicd() -> UInt64 { hasLoader() && loaderWord(8) != 0 ? loaderWord(8) : 0x0800_0000 }
func gicr() -> UInt64 { hasLoader() && loaderWord(9) != 0 ? loaderWord(9) : 0x080A_0000 }

/// The redistributor frame of this core: the frame whose GICR_TYPER affinity is the core's MPIDR (frames are 128 KiB, 256 KiB with VLPIS).
/// If no frame names the core (QEMU on hvf, whose GICR_TYPER reads 0 in every frame: Apple's GIC), the frame is the core's dense index
/// times 128 KiB, and `gicByIndexAddress` counts how many cores were placed that way: it is said at boot, never silent.
let gicByIndexAddress: UInt64 = kdata + 0xD070
func redistributor(_ mpidr: UInt64, index: UInt64) -> UInt64? {
    let want = (((mpidr >> 32) & 0xff) << 24) | (mpidr & 0xff_ffff)
    var base = gicr()
    var n = 0
    while n < 64 {
        let lo = UInt64(arch_mmio_read32(base + 8)), hi = UInt64(arch_mmio_read32(base + 12))
        if hi == want { return base }
        if lo & 0x10 != 0 { break }                           // Last
        base += lo & 0x2 != 0 ? 0x4_0000 : 0x2_0000
        n += 1
    }
    if hasLoader() { return nil }                              // a board's TYPER is the truth: no guessing
    _ = unsafe NativeWorld.fetchAdd(unsafe ptr(gicByIndexAddress), 1, .acqRel)
    return gicr() + index * 0x2_0000
}

/// The distributor, once, by the boot core: affinity routing and group-1 enabled.
func gicDistributorInit() {
    let iidr = arch_mmio_read32(gicd() + 8)                    // GICD_IIDR: a GIC-700 with erratum 2941627 (endWired)
    unsafe gicEndNeedsDeactivate = iidr & 0xFF0E_0FFF == 0x0400_043B || iidr & 0xFF0F_0FFF == 0x0402_043B
    arch_mmio_write32(gicd(), (1 << 4) | (1 << 1))             // ARE_NS, EnableGrp1NS
    _ = gicdSettled()
}

/// Waits until the distributor has taken in the writes before (GICD_CTLR.RWP): only then is an interrupt just turned off sure not to be taken.
/// Bounded: false if it never does, which is said once.
nonisolated(unsafe) private var gicdStuckSaid = false
func gicdSettled() -> Bool {
    var spin = 0
    while arch_mmio_read32(gicd()) & 0x8000_0000 != 0 { spin += 1; if spin >= 1_000_000 { break } }
    if spin < 1_000_000 { return true }
    if unsafe !gicdStuckSaid { unsafe gicdStuckSaid = true; console { putsRaw("athanor: gic: the distributor does not take in a write (RWP stays set)\n") } }
    return false
}

/// This core's redistributor and CPU interface. Returns 0 if an SGI to itself arrived (the self-test), 1 if no redistributor has this core's affinity, else 100 + what it read.
func gicCpuInit(_ core: UInt64) -> UInt64 {
    guard let rd0 = redistributor(mpidrOf(core), index: core) else { return 1 }
    let waker = arch_mmio_read32(rd0 + 0x14)
    arch_mmio_write32(rd0 + 0x14, waker & ~2)                  // ProcessorSleep off
    var spin = 0
    while arch_mmio_read32(rd0 + 0x14) & 4 != 0 && spin < 1_000_000 { spin += 1 }        // ChildrenAsleep
    let sgi = rd0 + 0x1_0000
    arch_mmio_write32(sgi + 0x80, 0xffff_ffff)                 // IGROUPR0: group 1
    arch_mmio_write32(sgi + 0xD00, 0)                          // IGRPMODR0: non-secure
    arch_mmio_write32(sgi + 0x400, 0x8080_8080)                // IPRIORITYR: SGIs 0-3
    arch_mmio_write32(sgi + 0x100, 0xffff)                     // ISENABLER0: SGIs 0-15
    arch_gic_cpu_enable()
    // the self-test: an SGI to this core must wake a masked `wfi` and read back as interrupt 0
    arch_sgi(mpidrOf(core))
    arch_wfi()
    let got = takeInterrupt()
    return got == 0 ? 0 : 100 + got
}

/// Wakes `core`.
func kick(_ core: UInt64) {
    if rd(pollAddress) != 0 { return }                    // E2: the other core is spinning on its own condition
    if rd(wakeAddress) == 1 { arch_sgi(mpidrOf(core)) } else { arch_sev() }
}

/// Sleeps until woken: one `wfe`, or one `wfi` and the acknowledgements of whatever woke it. Callers loop on their own condition.
func idleWait() {
    let mode = rd(wakeAddress)
    if rd(pollAddress) != 0 && (arch_core_index() == 0 || arch_core_index() == rd(peerAddress)) { return }   // E2: the client's core and the server's poll; the caller loops on its condition
    if mode == 1 || (mode >= 2 && arch_core_index() >= mode) {
        arch_wfi()
        while takeInterrupt() != 1023 {}
    } else { arch_wfe() }
}

/// Every other core, both ways (a new run: whichever way an idle core waits, it hears).
func kickAll(_ me: UInt64) {
    arch_sev()
    if rd(gicReadyAddress) == coresOnline {
        var c: UInt64 = 0
        while c < coresOnline { if c != me { arch_sgi(mpidrOf(c)) }; c += 1 }
    }
}
func athanor_kick(_ core: UInt64) { kick(core) }

/// The virtual timer's interrupt (PPI 27) on this core: group 1, enabled. Its handler is `kernelIrqLower` (ThreadTest.swift).
func gicEnableTimer(_ core: UInt64) {
    arch_el0_counter()
    guard let rd0 = redistributor(mpidrOf(core), index: core) else { return }
    let sgi = rd0 + 0x1_0000
    arch_mmio_write32(sgi + 0x41c, 0x8080_8080)                // IPRIORITYR for PPIs 24-27
    arch_mmio_write32(sgi + 0x100, 0xffff | (1 << 27))         // ISENABLER0
}

/// Takes the interrupt pending on this core, if any: its id (1020 to 1023: none). It is ended after its Line has fired, which masks a wired one:
/// ended before that, a level interrupt, still up, would be taken and counted again.
func takeInterrupt() -> UInt64 {
    let id = arch_gic_ack()
    if id >= 1020 && id < 1024 { return id }
    lineInterrupt(id)
    arch_gic_end(id)
    if unsafe gicEndNeedsDeactivate, id >= 32, id < 1020 { endWired(id) }
    return id
}

/// Arm erratum 2941627 (GIC-700, the CIX Sky1's): a wired interrupt ended on a core other than the one it is routed to now (STEER moved it while it was
/// active) can stay active, and is then never taken again. Such a one is deactivated through the distributor too, once its end has completed.
nonisolated(unsafe) private var gicEndNeedsDeactivate = false
private func endWired(_ id: UInt64) {
    let route = arch_mmio_read64(gicd() + 0x6000 + id * 8)     // GICD_IROUTER
    if route & 1 << 31 != 0 || route & 0xff_00ff_ffff == mpidrOf(arch_core_index()) & 0xff_00ff_ffff { return }   // to any core, or to this one
    arch_dsb_sy()
    arch_mmio_write32(gicd() + 0x380 + id / 32 * 4, 1 << UInt32(id % 32))   // GICD_ICACTIVER
}

/// An interrupt has been acknowledged: a wired one (an SPI) or a message (an LPI from the ITS) goes to the Line bound to it, if any.
func lineInterrupt(_ id: UInt64) {
    if id >= 32, id < 1020 { Lines.fire(key: id) } else if id >= itsFirstLpi, id < itsFirstLpi + itsEvents { Lines.fire(key: 1024 + id - itsFirstLpi) }
}

/// While the system runs (userboot), the cores that run no thread take interrupts too: Lines are steered to every core. They sleep in `wfi`
/// (which a masked interrupt ends) and drain what came; the cores that run threads are kicked by SGI (`wakeAddress` 1).
nonisolated(unsafe) var interruptsEverywhereWord: UInt64 = 0
@inline(never) func interruptsEverywhere() -> UnsafeMutableRawPointer {
    withUnsafeMutablePointer(to: &interruptsEverywhereWord) { UnsafeMutableRawPointer($0) }
}

/// Every interrupt pending on this core, acknowledged: wired ones go to their Lines. The core is idle and unmasked by `wfi` alone.
func drainInterrupts() {
    while takeInterrupt() != 1023 {}
}
