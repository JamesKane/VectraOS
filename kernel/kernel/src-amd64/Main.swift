// [BM] The amd64 harness's entry: what the boot core says once the loader's handoff is read. The arm64 harness (kernel/src/Main.swift) is
// the milestone-by-milestone original; this one grows with the amd64 slices (docs/athanor-rework-scope.md, "amd64").
import KernelC

let maxCores = 16
nonisolated(unsafe) var coresOnline: UInt64 = 1

// The handoff's words, through the core (core/Handoff.swift).
var ramBase: UInt64 { Crucible.ramBase }
func loaderWord(_ i: UInt64) -> UInt64 { Handoff.word(i) }
func hasLoader() -> Bool { Handoff.isPresent }
func coreCount() -> UInt64 { hasLoader() ? min(loaderWord(3), UInt64(maxCores)) : 1 }

@_cdecl("kernel_main")
public func kernelMain(_ core: UInt64) {
    arch_idt_init()
    arch_cpu_init(0)
    if hasLoader() { uartBase = loaderWord(1) }
    console {
        if hasLoader() {
            putsRaw("athanor: platform from the loader's handoff: uart "); putHexRaw(uartBase)
            putsRaw(", "); putDecRaw(loaderWord(3)); putsRaw(" cores listed, TSC "); putDecRaw(loaderWord(7)); putsRaw(" Hz\n")
        } else {
            putsRaw("athanor: no loader handoff\n")
        }
    }
    if let missing = Crucible.lacks {
        console { putsRaw("athanor: PANIC: this CPU is below the baseline: it has no "); putsRaw(missing); putsRaw("\n") }
        arch_halt()
    }
    bootFrameTable()
    reportHandoffMemory()
    seedRandom()
    Log.start()
    panicRecordBoot()                                           // the log runs: a record the last boot left is read, and `athanor.panic=` may now panic
#if !ATHANOR_RELEASE
    panicTest()
#endif
    coresOnline = startCores()
    console { putsRaw("athanor: "); putDecRaw(coresOnline); putsRaw(" cores online\nathanor:"); putKernelPlace(); putsRaw("\n") }
    if Crucible.endedInService != 0 {                                           // a warm boot taken in a trap (Crucible.endInService)
        console { putsRaw("athanor: lapic: "); putDecRaw(Crucible.endedInService); putsRaw(" interrupts the last kernel left in service were ended\n") }
    }
#if !ATHANOR_RELEASE
    panicBesideLock()
    let testing = commandLineNumber("athanor.selftest=") != 0
    if testing {
        lapicSelfTest()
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
    multiCoreTest(started: coresOnline)
    console { putsRaw("athanor: amd64 slice 1 done\n") }
    arch_halt()
#endif
}
