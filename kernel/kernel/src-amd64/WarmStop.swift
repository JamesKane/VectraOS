// [BM] Warm boot, amd64: the machine's last step (core/WarmBoot.swift staged the request). Every core looks at the request word where it can be told
// anything: at the top of every trap (the caller's kick is one) and after an idle `hlt`. A core other than 0 turns its timer off and parks: it jumps to
// a few bytes outside everything the copy writes, whose first instruction sets the core's halted word and the rest `hlt` with interrupts off
// (arch/amd64/warm.S; the new kernel starts it with INIT and SIPI, as at a cold boot). Core 0 waits until every other core's word is set, with no
// time limit (a core still running the old kernel's code while the copy overwrites it would run anything), masks the interrupts the old kernel had
// wired, and jumps. A request can come from any core: the caller kicks the others and then checks too, so it ends as they do.
import KernelC

/// The machine's WARM_BOOT: does not return (the core halts, or becomes the new kernel).
func warmBootRequest(_ control: UInt64) -> Never {
    guard smpBase != 0 else { arch_halt() }
    arch_warm_park_install()                                                  // before any core can see the request
    Smp.store(Smp.warmRequest, control)
    var c: UInt64 = 0
    while c < coresOnline { if c != UInt64(Crucible.currentCore) { Crucible.kick(Int(c)) }; c += 1 }
    warmCheck()
    arch_halt()
}

func warmCheck() {
    guard smpBase != 0 else { return }
    let control = Smp.load(Smp.warmRequest)
    if control == 0 { return }
    Crucible.stopTimer()
    let core = UInt64(Crucible.currentCore)
    if core != 0 { arch_warm_park(smpBase + (Smp.warmHalted + core) * 8) }
    var c: UInt64 = 1
    while c < coresOnline {
        while Smp.load(Smp.warmHalted + c) == 0 { arch_pause(); Crucible.serviceFlush() }     // not `relax`: it looks for the request, which is this
        c += 1
    }
    Lines.maskAll()
    arch_warm_enter(control)
}
