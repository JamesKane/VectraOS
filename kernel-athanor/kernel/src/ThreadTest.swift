// [BM] The first threads: the boot core runs a Domain's threads on the core's run queue. The boot thread (an EL0 program,
// arch/arm64/thread_test.S) makes a scheduling context and a thread through the calls and spins until the thread has run, which only
// the timer can allow; a second thread faults and ends. The kernel reports from state: preemptions taken, exits, fault kills, frames.
// `abiMode` 3 routes the program's calls, faults and the timer here; the test's own report call (0xff) ends the run.
import KernelC

nonisolated(unsafe) var threadPassed: UInt64 = 0
nonisolated(unsafe) var threadTotal: UInt64 = 0
nonisolated(unsafe) var threadUnitTicks: UInt64 = 0

/// Arms the timer for the thread that now runs on this core: its slice, in milliseconds of the counter.
func armSlice(_ core: Int) {
    let t = Scheduler.current(core)
    if t != 0 { arch_timer_arm(Thread.slice(t) &* threadUnitTicks) }
}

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
          let sched = SchedContext.create(kind: .fixed, priority: 5, quantum: 2, budget: 0, period: 0),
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
    console {
        putsRaw("athanor: threads: "); putDecRaw(threadPassed); putsRaw(" of "); putDecRaw(threadTotal)
        putsRaw(" checks passed, preempted "); putsRaw(pre > 0 ? "yes" : "NEVER"); putsRaw(", "); putDecRaw(exits); putsRaw(" exits, ")
        putDecRaw(kills); putsRaw(" fault kill, "); putDecRaw(leaked); putsRaw(" frames leaked\n")
    }
}

/// The interrupt taken at EL0: the timer ends the slice; anything else is acknowledged and ignored.
@_cdecl("kernel_irq_lower")
public func kernelIrqLower(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64) {
    let id = arch_gic_ack()
    guard abiMode == 3, id == 27 else { return }
    arch_timer_stop()
    let core = Int(arch_core_index())
    if Kernel.enter(core: core, cause: .tick, frame: UInt64(UInt(bitPattern: frame))) == .resume { armSlice(core) } else { arch_leave_user() }
}

/// The program's calls and faults, while abiMode is 3.
func threadTrap(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64) {
    let core = Int(arch_core_index())
    let f = UInt64(UInt(bitPattern: frame))
    if esr >> 26 == 0x15, unsafe frame[8] == 0xff {                          // the test's own report: not a kernel call
        threadPassed = unsafe frame[0]; threadTotal = unsafe frame[1]
        arch_leave_user()
    }
    let cause: Cause = esr >> 26 == 0x24 ? .fault(address: arch_far(), write: esr & (1 << 6) != 0) : .call
    if esr >> 26 != 0x24, esr >> 26 != 0x15 { arch_psci_system_off() }
    let before = Scheduler.current(core)                 // a call or a filled fault leaves the slice running: the timer is not re-armed
    guard Kernel.enter(core: core, cause: cause, frame: f) == .resume else { arch_timer_stop(); arch_leave_user() }
    if Scheduler.current(core) != before { armSlice(core) }
}
