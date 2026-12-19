// [BM] Warm boot, amd64: the machine's last step (core/WarmBoot.swift staged the request). Every core looks at the request word where it can be told
// anything: at the top of every trap (the caller's kick is one) and after an idle `hlt`. A core other than 0 turns its timer off and halts with
// interrupts off (the new kernel starts it with INIT and SIPI, as at a cold boot); core 0 waits for each, masks the interrupts the old kernel had
// wired, and jumps (arch/amd64/warm.S). A request can come from any core: the caller kicks the others and then checks too, so it ends as they do.
import KernelC

/// The machine's WARM_BOOT: does not return (the core halts, or becomes the new kernel).
func warmBootRequest(_ control: UInt64) -> Never {
    guard smpBase != 0 else { arch_halt() }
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
    if Crucible.currentCore != 0 {
        _ = Smp.add(Smp.warmStopped, 1)
        arch_halt()
    }
    var spins: UInt64 = 0
    while Smp.load(Smp.warmStopped) < coresOnline - 1, spins < 3_000 { Crucible.stall(microseconds: 1_000); spins += 1 }
    Crucible.stall(microseconds: 1_000)                                       // the last to count itself reaches its `hlt`
    Lines.maskAll()
    arch_warm_enter(control)
}
