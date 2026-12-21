// [BM] The boot core's LAPIC starts with nothing in service (Crucible.startLapic ends what a kernel before it left; a warm boot taken in a
// trap leaves that trap's vector in service, and then no timer tick ever comes). The test leaves one there itself: a kick to this core is
// taken and its handler returns without the end of interrupt (Trap.swift, while `lapicHold` is 1), then the LAPIC is started again, as a
// new kernel starts it. Judged by state: one in service before, one ended, none after.
import KernelC

/// 1: the next kick on this core is held in service (the test's); 2: it was.
nonisolated(unsafe) var lapicHold: UInt64 = 0

func lapicSelfTest() {
    let ended = Crucible.endedInService
    lapicHold = 1
    Crucible.kick(Crucible.currentCore)                                    // pending until interrupts are on: arch_idle's `sti; hlt` takes it
    var tries = 0
    while lapicHold == 1, tries < 1000 { arch_idle(); tries += 1 }
    let held = Crucible.inService()
    Crucible.startLapic()
    let after = Crucible.inService()
    lapicHold = 0
    console {
        putsRaw("athanor: lapic: "); putDecRaw(held); putsRaw(" interrupt held in service, "); putDecRaw(Crucible.endedInService &- ended)
        putsRaw(" ended at start, "); putDecRaw(after); putsRaw(" after\n")
    }
}
