// [BM] Warm boot, arm64: the machine's last step (core/WarmBoot.swift staged the request). Every core looks at `warmRequestAddress` where it can be told
// anything: a spinning core after each `wfe`, a core in user mode when an interrupt arrives, the boot core's idle. A core other than 0 turns its timer off
// and goes off through PSCI (the new kernel starts it again); core 0 waits for each to be off, masks the interrupts the old kernel had wired, and
// jumps (arch/arm64/warm.S). A request can come from any core: the caller kicks the others and then checks too, so it ends as they do.
import KernelC

let warmRequestAddress: UInt64 = benchBase + 0xb00      // the control page's address once a warm boot is asked for; 0 before
let warmStoppedAddress: UInt64 = benchBase + 0xb08      // cores that have gone off

/// The machine's WARM_BOOT: does not return (the core goes off, or becomes the new kernel).
func warmBootRequest(_ control: UInt64) -> Never {
    unsafe NativeWorld.store(ptr(warmRequestAddress), control, .release)
    kickAll(arch_core_index())
    warmCheck()
    arch_halt()
}

func warmCheck() {
    let control = unsafe NativeWorld.load(ptr(warmRequestAddress), .acquire)
    if control == 0 { return }
    arch_timer_stop()
    let core = arch_core_index()
    if core != 0 {
        _ = unsafe NativeWorld.fetchAdd(ptr(warmStoppedAddress), 1, .acqRel)
        while true { _ = arch_psci_call(0x8400_0002, 0, 0); arch_wfe() }               // CPU_OFF: does not return
    }
    let start = arch_cntvct_fast(), limit = arch_cntfrq() * 3
    var c: UInt64 = 1
    while c < coresOnline {
        while arch_psci_call(0xC400_0004, mpidrOf(c), 0) != 1, arch_cntvct_fast() &- start < limit { arch_wfe() }     // AFFINITY_INFO: 1 is off
        c += 1
    }
    Lines.maskAll()
    itsOff()
    drainInterrupts()
    arch_warm_enter(control)
}
