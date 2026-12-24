// [BM] The first threads: the boot core runs a Domain's threads on the core's run queue. The boot thread (an EL0 program,
// arch/arm64/thread_test.S) makes a scheduling context and a thread through the calls and spins until the thread has run, which only
// the timer can allow; a second thread faults and ends. The kernel reports from state: preemptions taken, exits, fault kills, frames.
// `abiMode` 3 routes the program's calls, faults and the timer here; the test's own report call (0xff) ends the run.
import KernelC

nonisolated(unsafe) var threadPassed: UInt64 = 0
nonisolated(unsafe) var threadTotal: UInt64 = 0
nonisolated(unsafe) var threadUnitTicks: UInt64 = 0

/// Arms the timer for the thread that now runs on this core: its slice, in milliseconds of the counter.
func armSlice(_ core: Int) { Deadlines.program(core) }

func threadSelfTest() {
    guard hasLoader() else { return }
    let free0 = FrameTable.freeFrames
    func fail(_ why: StaticString) { console { putsRaw("athanor: threads: setup failed: "); putsRaw(why); putsRaw("\n") } }
    guard Scheduler.boot(cores: 1) else { fail("scheduler"); return }
    guard Kernel.boot() else { fail("arenas"); return }
    guard let dom = Domain.create(), let code = MemoryObject.create(Kernel.arena(.memory), pages: 1, eager: true),
          let data = MemoryObject.create(Kernel.arena(.memory), pages: 2, eager: false) else { fail("objects"); return }
    let ch = MemoryObject.header(Arena.data(Kernel.arena(.memory), code.index)), dh = MemoryObject.header(Arena.data(Kernel.arena(.memory), data.index))
    let rx = Access(bits: 5), rw = Access(bits: 3)
    let (s1, at) = Domain.map(dom, header: ch, objectPages: 1, offset: 0, pages: 1, hint: 0, access: rx, ceiling: rx, eager: true)
    let (s2, d) = Domain.map(dom, header: dh, objectPages: 2, offset: 0, pages: 2, hint: 0, access: rw, ceiling: rw, eager: false)
    guard s1 == .ok, s2 == .ok, d == at + 0x1000 else { fail("mappings"); return }
    let start = arch_thr_blob_start(), bytes = arch_thr_blob_end() &- start
    let frame = UInt64(CorePages.lookup(ch, 0)) << 12
    var i: UInt64 = 0
    while i < bytes { Crucible.writeWord(frame + i, Crucible.readWord(start + i)); i += 8 }
    arch_sync_icache(frame, bytes)
    // The boot thread's capability to its own domain, and the thread itself: priority 5, started on the boot core.
    guard let dobj = Arena.allocate(Kernel.arena(.domain), data: dom),
          let dhandle = CapTable.install(Domain.capTable(dom), kind: .domain, index: dobj.index, objectGeneration: dobj.generation, rights: .manage),
          let sched = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0),
          let boot = Thread.create(domain: dom, sched: sched, entry: at, sp: 0, arg: dhandle.raw, core: 0) else { fail("boot thread"); return }
    Scheduler.enqueue(boot, on: 0)
    threadUnitTicks = arch_cntfrq() / 1000                   // a slice tick is a millisecond
    gicEnableTimer(0)
    guard let frameMem = FrameTable.alloc() else { fail("frame"); return }
    abiMode = 3
    guard Kernel.begin(core: 0, frame: frameMem) == .resume else { fail("begin"); return }
    armSlice(0)
    arch_run_frame(frameMem)
    arch_timer_stop()
    abiMode = 0
    Crucible.activateBoot()
    let exits = Kernel.exits, pre = Kernel.preemptions, kills = Kernel.faultKills
    FrameTable.free(frameMem)
    SchedContext.release(sched)                              // the boot thread's context was made by the kernel, not by a call
    Thread.setState(boot, .exited); Thread.release(boot)
    Kernel.teardown()
    Scheduler.shutdown()
    let leaked = free0 &- FrameTable.freeFrames
    // A timer goes off when its time has come and not before, however far away that is.
    var wrong = false, seconds: UInt64 = 1
    while seconds <= 1 << 20 { arch_timer_arm(arch_cntvct() + seconds * arch_cntfrq()); if arch_timer_due() == 1 { wrong = true }; seconds *= 4 }
    arch_timer_arm(arch_cntvct() + 1)
    let from = arch_cntvct()
    while arch_cntvct() - from < 2 {}
    if arch_timer_due() == 0 { wrong = true }                 // it can tell
    arch_timer_stop()
    if wrong { threadPassed -= 1 }
    console {
        if wrong { putsRaw("athanor: threads: FAILED: a timer goes off when its time comes, and not before\n") }
        putsRaw("athanor: threads: "); putDecRaw(threadPassed); putsRaw(" of "); putDecRaw(threadTotal)
        putsRaw(" checks passed, preempted "); putsRaw(pre > 0 ? "yes" : "NEVER"); putsRaw(", "); putDecRaw(exits); putsRaw(" exits, ")
        putDecRaw(kills); putsRaw(" fault kill, "); putDecRaw(leaked); putsRaw(" frames leaked\n")
    }
}

/// The interrupt taken at EL0: the timer ends the slice; anything else is acknowledged and ignored.
@_cdecl("kernel_irq_lower")
public func kernelIrqLower(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64, _ disr: UInt64) {
    let id = takeInterrupt()                                                       // a wired interrupt or a message has fired its Line by now
    warmCheck()                                                                    // a warm boot asked for: this core goes off, or (core 0) becomes the new kernel
    let line = id >= 32 && (id < 1020 || id >= itsFirstLpi)
    if line { guard abiMode == 3 else { return } }                                 // in a thread: a waiter it woke here may outrank it, as a kick
    if abiMode == 3, disr >> 31 & 1 != 0 { unsafe serrorTrap(frame, syndrome: deferredSError(disr)) }   // an SError deferred at entry: the interrupted thread's fault first
    let core = Int(arch_core_index())
    if line || id < 16, abiMode == 3 {                                             // another core's kick (an SGI), or a Line's wake here: the kernel looks again at what runs here
        let before = Scheduler.current(core)
        guard Kernel.enter(core: core, cause: .kick, frame: UInt64(UInt(bitPattern: frame))) == .resume else { arch_timer_stop(); arch_leave_user() }
        if Scheduler.current(core) != before { armSlice(core) }
        return
    }
    guard abiMode == 3, id == 27 else { return }
    arch_timer_stop()
    if Kernel.enter(core: core, cause: .tick, frame: UInt64(UInt(bitPattern: frame))) == .resume { armSlice(core) } else { arch_leave_user() }
}

/// The program's calls and faults, while abiMode is 3.
func threadTrap(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64) {
    let core = Int(arch_core_index())
    let f = UInt64(UInt(bitPattern: frame))
    if esr >> 26 == 0x15, unsafe frame[8] == 0xff {                          // the test's own report: not a kernel call
        threadPassed = unsafe frame[0]; threadTotal = unsafe frame[1]
        if unsafe NativeWorld.load(ptr(mcGoAddress), .acquire) == 1 {            // the several-core run: the boot core is waiting for this, in its own loop
            unsafe NativeWorld.store(ptr(mcReportedAddress), 1, .release)
            arch_sgi(mpidrOf(0)); arch_sev()
        }
        arch_timer_stop()
        arch_leave_user()
    }
    let dfsc = esr & 0x3f
    let cause: Cause
    switch esr >> 26 {
    case 0x15: cause = .call
    case 0x20, 0x24:                                       // an instruction abort (its syndrome has no write bit), a data abort
        cause = .fault(address: arch_far(), write: esr >> 26 == 0x24 && esr & (1 << 6) != 0, translation: dfsc >= 4 && dfsc <= 7, syndrome: esr)
    case 0x01:                                             // a wfi: a hint, which may end at once. (Not a wfe, bit 0 of the syndrome: EL0 runs it, el0.h.)
#if !ATHANOR_RELEASE
        if esr & 1 != 0 { _ = unsafe NativeWorld.fetchAdd(ptr(trappedWaitsAddress), 1, .relaxed) }
#endif
        unsafe frame[32] &+= 4; return
    default:
        // Any other exception is the thread's fault, never the kernel's: a brk (a Swift trap), an undefined instruction, a system register, vector or
        // debug access EL0 may not make, a misaligned pc or sp, an illegal state. A permission fault at its pc, the ESR its syndrome. (Only an abort
        // and a misaligned pc say something in FAR, and for the second it is the pc.)
        cause = .fault(address: unsafe frame[32], write: false, translation: false, syndrome: esr)
    }
    let before = Scheduler.current(core)                 // a call or a filled fault leaves the slice running: the timer is not re-armed
    guard Kernel.enter(core: core, cause: cause, frame: f) == .resume else { arch_timer_stop(); arch_leave_user() }
    if Scheduler.current(core) != before { armSlice(core) }
}

// MARK: several cores
// Shared words between the boot core and the others (Cores.swift).
var mcGoAddress: UInt64 { coreWord(5) }          // 1: the other cores run the scheduler (until mcDone)
var mcDoneAddress: UInt64 { coreWord(6) }
var mcExitedAddress: UInt64 { coreWord(7) }      // cores that left the loop
var mcTimersAddress: UInt64 { coreWord(8) }      // cores whose timer was still armed when they went idle at the end
var mcReportedAddress: UInt64 { coreWord(9) }      // the boot thread has reported (from whichever core it was on)
var mcFramesAddress: UInt64 { coreWord(11) }      // each core's frame, by index (8 bytes each)
#if !ATHANOR_RELEASE
var userWaitsAddress: UInt64 { coreWord(12) }     // cores that let EL0 run `wfe`, as each stops running threads (`arch_el0_waits`)
var trappedWaitsAddress: UInt64 { coreWord(13) }  // `wfe`s of EL0 that trapped all the same
#endif
var mcCoresAddress: UInt64 { coreWord(10) }      // how many cores, from core 0, run threads while mcGo is 1

/// A core other than the boot core, while the multi-core test or the system runs: pick a thread, run it until it idles the core, wait to be kicked.
/// When it idles after userboot's domain has ended it kicks the boot core, which is waiting for that to end the run.
func athanorCoreLoop(_ core: UInt64, until end: UInt64 = mcDoneAddress) {
    gicEnableTimer(core)
    let frame = unsafe NativeWorld.load(ptr(mcFramesAddress + core * 8), .acquire)
    Scheduler.join(Int(core))
    while unsafe NativeWorld.load(ptr(end), .acquire) == 0 {
        if Kernel.begin(core: Int(core), frame: frame) == .resume {
            armSlice(Int(core))
            arch_run_frame(frame)                          // returns when the core has nothing left to run
        } else {
            if core != 0, userbootEnded() { kick(0) }
            Deadlines.program(Int(core))                    // the earliest deadline of a wait, if any, wakes it
            arch_wfi()                                     // a kick (SGI) or the end
            warmCheck()
            arch_timer_stop(); Kernel.expire(Int(core))
            drainInterrupts()
        }
    }
    _ = unsafe NativeWorld.fetchAdd(ptr(mcTimersAddress), arch_timer_enabled(), .acqRel)
    arch_timer_stop()
    if end == mcDoneAddress {
#if !ATHANOR_RELEASE
        _ = unsafe NativeWorld.fetchAdd(ptr(userWaitsAddress), arch_el0_waits(), .acqRel)
#endif
        _ = unsafe NativeWorld.fetchAdd(ptr(mcExitedAddress), 1, .acqRel)
        arch_sev()
    }
}

/// Userboot's other cores: a trap frame each, then cores 1 to `cores - 1` leave their idle loop for `athanorCoreLoop`. `false` when a frame is missing.
func userCoresStart(_ cores: UInt64) -> Bool {
    guard cores > 1 else { return true }
    var c: UInt64 = 1
    while c < cores {
        guard let f = FrameTable.alloc() else { while c > 1 { c -= 1; FrameTable.free(unsafe NativeWorld.load(ptr(mcFramesAddress + c * 8), .relaxed)) }; return false }
        unsafe NativeWorld.store(ptr(mcFramesAddress + c * 8), f, .relaxed)
        c += 1
    }
    unsafe NativeWorld.store(ptr(mcDoneAddress), 0, .relaxed); unsafe NativeWorld.store(ptr(mcExitedAddress), 0, .relaxed)
    unsafe NativeWorld.store(ptr(mcTimersAddress), 0, .relaxed)
#if !ATHANOR_RELEASE
    unsafe NativeWorld.store(ptr(userWaitsAddress), 0, .relaxed)
#endif
    unsafe NativeWorld.store(ptr(mcCoresAddress), cores, .relaxed)
    unsafe NativeWorld.store(ptr(mcGoAddress), 1, .release)
    kickAll(0)
    return true
}

/// The end of userboot's run: the other cores leave `athanorCoreLoop` (each has its timer off when it does), and their frames go.
func userCoresStop(_ cores: UInt64) {
    guard cores > 1 else { return }
    unsafe NativeWorld.store(ptr(mcDoneAddress), 1, .release)
    var c: UInt64 = 1
    while c < cores { arch_sgi(mpidrOf(c)); c += 1 }
    arch_sev()
    while unsafe NativeWorld.load(ptr(mcExitedAddress), .acquire) < cores - 1 { arch_wfe() }
    unsafe NativeWorld.store(ptr(mcGoAddress), 0, .release)
    arch_sev()
    c = 1
    while c < cores { FrameTable.free(unsafe NativeWorld.load(ptr(mcFramesAddress + c * 8), .relaxed)); c += 1 }
}

#if !ATHANOR_RELEASE
/// After userboot's run (its other cores have stopped): on how many of its cores EL0 could wait for an event, read from each core's own registers at the
/// end, and how many `wfe`s trapped.
func userWaitsReport(_ cores: UInt64) {
    let others = cores > 1 ? unsafe NativeWorld.load(ptr(userWaitsAddress), .acquire) : 0
    let trapped = unsafe NativeWorld.load(ptr(trappedWaitsAddress), .acquire)
    console {
        putsRaw("athanor: user mode waits with wfe, the event stream on, on "); putDecRaw(others + arch_el0_waits()); putsRaw(" of "); putDecRaw(cores)
        putsRaw(" cores; "); putDecRaw(trapped); putsRaw(" trapped\n")
    }
}
#endif

func multiCoreTest(started: UInt64) {
    guard hasLoader(), started > 1 else { return }
    let free0 = FrameTable.freeFrames
    func fail(_ why: StaticString) { console { putsRaw("athanor: threads on cores: setup failed: "); putsRaw(why); putsRaw("\n") } }
    guard Scheduler.boot(cores: Int(started)), Kernel.boot() else { fail("scheduler"); return }
    guard let dom = Domain.create(), let code = MemoryObject.create(Kernel.arena(.memory), pages: 1, eager: true),
          let data = MemoryObject.create(Kernel.arena(.memory), pages: 2, eager: false) else { fail("objects"); return }
    let ch = MemoryObject.header(Arena.data(Kernel.arena(.memory), code.index)), dh = MemoryObject.header(Arena.data(Kernel.arena(.memory), data.index))
    let rx = Access(bits: 5), rw = Access(bits: 3)
    let (s1, at) = Domain.map(dom, header: ch, objectPages: 1, offset: 0, pages: 1, hint: 0, access: rx, ceiling: rx, eager: true)
    let (s2, d) = Domain.map(dom, header: dh, objectPages: 2, offset: 0, pages: 2, hint: 0, access: rw, ceiling: rw, eager: false)
    guard s1 == .ok, s2 == .ok, d == at + 0x1000 else { fail("mappings"); return }
    let start = arch_mc_blob_start(), bytes = arch_mc_blob_end() &- start
    let frame = UInt64(CorePages.lookup(ch, 0)) << 12
    var i: UInt64 = 0
    while i < bytes { Crucible.writeWord(frame + i, Crucible.readWord(start + i)); i += 8 }
    arch_sync_icache(frame, bytes)
    guard let dobj = Arena.allocate(Kernel.arena(.domain), data: dom),
          let dhandle = CapTable.install(Domain.capTable(dom), kind: .domain, index: dobj.index, objectGeneration: dobj.generation, rights: .manage),
          let sched = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0),
          let boot = Thread.create(domain: dom, sched: sched, entry: at, sp: 0, arg: dhandle.raw, core: 0), Kernel.register(boot) else { fail("boot thread"); return }
    var c: UInt64 = 0
    while c < started {                                      // a frame for each core's trap
        guard let f = FrameTable.alloc() else { fail("frames"); return }
        unsafe NativeWorld.store(ptr(mcFramesAddress + c * 8), f, .relaxed)
        c += 1
    }
    unsafe NativeWorld.store(ptr(mcDoneAddress), 0, .relaxed); unsafe NativeWorld.store(ptr(mcExitedAddress), 0, .relaxed)
    unsafe NativeWorld.store(ptr(mcTimersAddress), 0, .relaxed)
    unsafe NativeWorld.store(ptr(mcReportedAddress), 0, .relaxed)
    unsafe NativeWorld.store(ptr(mcCoresAddress), started, .relaxed)
    threadUnitTicks = arch_cntfrq() / 1000
    wr(wakeAddress, 1)                                       // idle cores are woken by SGI
    Scheduler.enqueue(boot, on: 0)
    gicEnableTimer(0)
    abiMode = 3
    unsafe NativeWorld.store(ptr(mcGoAddress), 1, .release)
    arch_sev()
    athanorCoreLoop(0, until: mcReportedAddress)             // the boot core is a core like the others until the boot thread reports
    // The boot thread reported: every worker has counted itself done. Let the other cores finish and say what they found.
    unsafe NativeWorld.store(ptr(mcDoneAddress), 1, .release)
    c = 1
    while c < started { arch_sgi(mpidrOf(c)); c += 1 }
    arch_sev()
    while unsafe NativeWorld.load(ptr(mcExitedAddress), .acquire) < started - 1 { arch_wfe() }
    abiMode = 0
    unsafe NativeWorld.store(ptr(mcGoAddress), 0, .release)
    Crucible.activateBoot()
    let exits = Kernel.exits
    var everyCoreRan = true
    c = 0
    while c < started { let n = Scheduler.switches(Int(c)); if n == 0 { everyCoreRan = false }; c += 1 }
    let timersArmed = unsafe NativeWorld.load(ptr(mcTimersAddress), .acquire)
    let passedInEL0 = threadPassed
    console {                                                  // before the records go
        putsRaw("athanor:   switches per core:")
        var k: UInt64 = 0
        while k < started { putsRaw(" "); putDecRaw(Scheduler.switches(Int(k))); k += 1 }
        putsRaw("\n")
    }
    c = 0
    while c < started { FrameTable.free(unsafe NativeWorld.load(ptr(mcFramesAddress + c * 8), .relaxed)); c += 1 }
    SchedContext.release(sched)
    Kernel.teardown()
    Scheduler.shutdown()
    wr(wakeAddress, 0)
    let leaked = free0 &- FrameTable.freeFrames
    var passed = passedInEL0
    if exits == 10 { passed += 1 }                                  // eight workers, the ping-pong thread, the server
    if everyCoreRan { passed += 1 }
    if timersArmed == 0 { passed += 1 }
    if leaked == 0 { passed += 1 }
    console {
        putsRaw("athanor: threads on "); putDecRaw(started); putsRaw(" cores: "); putDecRaw(passed); putsRaw(" of 12 checks passed, ")
        putDecRaw(leaked); putsRaw(" frames leaked\n")
        putsRaw("athanor:   exits "); putDecRaw(exits); putsRaw(", every core ran a thread: "); putsRaw(everyCoreRan ? "yes" : "NO")
        putsRaw(", timers armed at idle: "); putDecRaw(timersArmed); putsRaw("\n")
    }
}

// MARK: SErrors (design 07 §7)
// An SError taken from EL0 (vector 11), or one the entry's ESB deferred into DISR_EL1 (with RAS), is a fault of the thread that ran at EL0, delivered
// as an abort that cannot be filled is: to its domain's fault endpoint (kind 2, address 0, the syndrome's EC 0x2F), else its domain ends. The kernel
// does not stop. It stays imprecise: an error a device raises after the entry's ESB, while the kernel runs, is charged to the next thread to run at
// EL0 on this core; an error firmware takes first (SCR_EL3.EA) never reaches the kernel; and without RAS nothing is synchronised at entry.

/// ESR's form of a deferred SError: EC 0x2F, IL, and DISR_EL1's syndrome bits.
func deferredSError(_ disr: UInt64) -> UInt64 { 0x2f << 26 | 1 << 25 | disr & 0x1ff_ffff }

/// The running thread's SError, as a fault; the core then runs what the kernel picks (or goes idle).
func serrorTrap(_ frame: UnsafeMutablePointer<UInt64>, syndrome: UInt64) {
    let core = Int(arch_core_index())
    let before = Scheduler.current(core)
    guard Kernel.enter(core: core, cause: .fault(address: 0, write: false, translation: false, syndrome: syndrome), frame: UInt64(UInt(bitPattern: frame))) == .resume else {
        arch_timer_stop(); arch_leave_user()
    }
    if Scheduler.current(core) != before { armSlice(core) }
}

@_cdecl("kernel_serror_lower")
public func kernelSErrorLower(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64, _ disr: UInt64) {
    if abiMode == 3 { unsafe serrorTrap(frame, syndrome: esr); return }
    kernelException(11, esr, unsafe frame[32], 0, unsafe frame[30], unsafe frame[29])          // no thread to charge it to (a self-test's EL0 code): stop, as before
}
