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
        arch_sev()                                                                     // core 0 may be in its `wfe` below
        while true { _ = arch_psci_call(0x8400_0002, 0, 0); arch_wfe() }               // CPU_OFF: does not return
    }
    // Every other core first says it is going (each counts, then sends an event, so this `wfe` cannot miss the last), then is waited for until the
    // firmware has it off: until then it is still running this kernel's code, which the copy is about to overwrite. That second wait polls without
    // `wfe`: a core going off sends no event. Neither wait has a time limit (a core left running would run whatever the copy put under it).
    while unsafe NativeWorld.load(ptr(warmStoppedAddress), .acquire) < coresOnline - 1 { arch_wfe() }
    var c: UInt64 = 1
    while c < coresOnline {
        var state = arch_psci_call(0xC400_0004, mpidrOf(c), 0)                        // AFFINITY_INFO: 0 on, 1 off, 2 on pending; below 0 unsupported
        while state == 0 || state == 2 { state = arch_psci_call(0xC400_0004, mpidrOf(c), 0) }
        c += 1
    }
    Lines.maskAll()
    itsOff()
    drainInterrupts()
    arch_warm_enter(control)
}
