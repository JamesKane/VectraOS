// [BM] Milestone 1: every core boots, takes the console in turn, and reports itself.
import KernelC

let maxCores = 16
nonisolated(unsafe) var onlineWord: UInt64 = 0

@inline(never) func counterPointer() -> UnsafeMutableRawPointer {
    withUnsafeMutablePointer(to: &onlineWord) { UnsafeMutableRawPointer($0) }
}

@_cdecl("kernel_main")
public func kernelMain(_ core: UInt64) {
    if core == 0 {
        if hasLoader() { uartBase = loaderWord(1) }
        FrameTable.mapRanges()                                  // this core alone has the tables until it starts the others
        gicDistributorInit()
    }
    console {
        putsRaw("core "); putDecRaw(core)
        putsRaw(" up: EL"); putDecRaw(arch_current_el())
        putsRaw(", counter "); putDecRaw(arch_cntfrq()); putsRaw(" Hz, midr "); putHexRaw(arch_midr() & 0xffff_ffff)
        putsRaw(" mpidr "); putHexRaw(arch_mpidr() & 0xff_ffff_ffff); putsRaw("\n")
    }
    let gicStatus = gicCpuInit(core)
    if gicStatus == 0 { _ = unsafe NativeWorld.fetchAdd(ptr(gicReadyAddress), 1, .acqRel) }
    else { console { putsRaw("gic: core "); putDecRaw(core); putsRaw(" self-test status "); putDecRaw(gicStatus); putsRaw("\n") } }
    if arch_wide_asids() == 0 { unsafe Crucible.narrowIds = true }
    Crucible.noteCaches()
    // Counted after the line is out, so the boot core cannot power off mid-line.
    _ = unsafe NativeWorld.fetchAdd(counterPointer(), 1, .acqRel)
    arch_sev()
    if core != 0 { secondaryLoop(core) }

    // The boot core starts the others (PSCI CPU_ON) until the firmware refuses one.
    var started: UInt64 = 1
    var next: UInt64 = 1
    while next < coreCount() {
        let status = arch_psci_cpu_on(mpidrOf(next), arch_entry_address(), next)
        if status != 0 { break }
        started += 1; next += 1
    }
    while unsafe NativeWorld.load(counterPointer(), .acquire) < started { arch_wfe() }
    console {
        putsRaw("athanor: "); putDecRaw(started); putsRaw(" cores online\n")
        putsRaw("athanor:"); putKernelPlace(); putsRaw("\n")
    }
    console {
        if hasLoader() {
            putsRaw("athanor: platform from the loader's handoff: uart "); putHexRaw(uartBase); putsRaw(", psci ")
            putsRaw(loaderWord(2) == 0 ? "hvc" : "smc"); putsRaw(", "); putDecRaw(loaderWord(3)); putsRaw(" cores listed\n")
        } else {
            putsRaw("athanor: platform from QEMU virt defaults (no handoff)\n")
        }
    }
    console {
        putsRaw("athanor: code written: "); putsRaw(unsafe Crucible.codeCleans ? "cleaned" : "no clean"); putsRaw(", ")
        putsRaw(unsafe !Crucible.codeInvalidates ? "no invalidation" : Crucible.codeAliases || Crucible.codeShortLines ? "all invalidated" : "one page invalidated by address")
        putsRaw(" (this core's CTR_EL0 "); putHexRaw(arch_ctr()); putsRaw(")\n")
    }
    coresOnline = started
    bootFrameTable()
    reportHandoffMemory()
    seedRandom()
    itsBoot()                                                   // message interrupts: its tables are the kernel's from here on
    Log.start()
    panicRecordBoot()                                           // the log runs: a record the last boot left is read, and `athanor.panic=` may now panic
#if !ATHANOR_RELEASE
    panicTest()
    panicBesideLock()
    let testing = commandLineNumber("athanor.selftest=") != 0
    if testing {
        abiSelfTest()
        vmSelfTest()
        threadSelfTest()
    } else { console { putsRaw("athanor: self-tests: off (athanor.selftest=0)\n") } }
#endif
    runUserboot()                                               // the system itself: userboot runs until the machine is turned off or reset
#if ATHANOR_RELEASE
    arch_halt()
#else
    guard testing else { arch_halt() }
    multiCoreTest(started: started)
    console {
        putsRaw("gic: "); putDecRaw(rd(gicReadyAddress)); putsRaw(" of "); putDecRaw(started)
        putsRaw(" cores took an SGI sent to themselves (GICD "); putHexRaw(gicd()); putsRaw(", GICR "); putHexRaw(gicr())
        putsRaw("; "); putDecRaw(rd(gicByIndexAddress)); putsRaw(" redistributors placed by core index, not by GICR_TYPER)\n")
    }
    console { putsRaw("athanor: self-tests done\n") }
    if !hasLoader() { arch_psci_system_off() }                  // QEMU -kernel: nothing more can come
    arch_halt()
#endif
}

/// An exception taken while `kernelException` reported another (its stack was gone, say): one line that needs little, with the first one's cause.
@_cdecl("kernel_exception_again")
public func kernelExceptionAgain(_ vector: UInt64, _ esr: UInt64, _ elr: UInt64, _ far: UInt64, _ firstEsr: UInt64, _ firstElr: UInt64, _ firstFar: UInt64) {
    putsRaw("\nathanor: PANIC: exception in a panic, first esr "); putHexRaw(firstEsr); putsRaw(" elr "); putHexRaw(firstElr); putsRaw(" far "); putHexRaw(firstFar)
    putsRaw(", then vector "); putDecRaw(vector); putsRaw(" esr "); putHexRaw(esr); putsRaw(" elr "); putHexRaw(elr); putsRaw(" far "); putHexRaw(far)
    putKernelPlace(); putsRaw("\n")
    arch_halt()
}

@_cdecl("kernel_exception")
public func kernelException(_ vector: UInt64, _ esr: UInt64, _ elr: UInt64, _ far: UInt64, _ lr: UInt64, _ fp: UInt64) {
    putsRaw("\nathanor: PANIC: exception, vector "); putDecRaw(vector)
    putsRaw(" esr "); putHexRaw(esr); putsRaw(" elr "); putHexRaw(elr); putsRaw(" far "); putHexRaw(far)
    putsRaw(" lr "); putHexRaw(lr)
    // the frame records' return addresses, while they lie in the kernel's layout, which is all that is surely mapped, and the chain stays short
    var f = fp, n = 0
    while n < 8, f >= ramBase, f & 15 == 0, f < ramBase + Handoff.layoutBytes {
        let ret = unsafe UnsafePointer<UInt64>(bitPattern: UInt(f + 8))!.pointee
        putsRaw(n == 0 ? " frames " : " "); putHexRaw(ret)
        f = unsafe UnsafePointer<UInt64>(bitPattern: UInt(f))!.pointee; n += 1
    }
    putKernelPlace(); putsRaw("\n")
    PanicRecord.end()
    arch_halt()
}
