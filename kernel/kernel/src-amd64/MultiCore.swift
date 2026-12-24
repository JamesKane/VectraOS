// [BM] The thread test on several cores, amd64: the boot core and the cores startCores brought up run one scheduler. The boot thread (ring 3,
// arch/amd64/thread_mc.S) makes eight workers that add to one word, a ping-pong pair, a server taking 200 calls through a badge, and a
// signal_wait that times out; the kernel then says from state what each core did. Idle cores sleep in `hlt` and are woken by a kick.
import KernelC

/// A core other than the boot core, between tests: asleep, woken by a kick, until the test starts or the kernel ends.
func secondaryLoop(_ core: UInt64) {
    while true {
        if Smp.load(Smp.go) == 1, core < Smp.load(Smp.cores) {            // a core past the count goes on taking interrupts below
            athanorCoreLoop(core)
            while Smp.load(Smp.go) == 1, Smp.load(Smp.done) == 1 { arch_idle() }       // until the run ends, or the next begins (it clears `done` first)
        }
        arch_idle()
        warmCheck()
#if !ATHANOR_RELEASE
        holdLockIfAsked()
#endif
    }
}

/// A core of the multi-core test or of the system: pick a thread, run it until it idles the core, sleep until kicked (or until the timer of a wait).
/// When a core other than the boot core idles after userboot's domain has ended it kicks the boot core, which is waiting for that to end the run.
func athanorCoreLoop(_ core: UInt64, until end: UInt64 = Smp.done) {
    let frame = Smp.load(Smp.frames + core)
    Scheduler.join(Int(core))
    while Smp.load(end) == 0 {
        if Kernel.begin(core: Int(core), frame: frame) == .resume {
            armSlice(Int(core))
            arch_run_frame(frame)                          // returns when the core has nothing left to run
        } else {
            if core != 0, userbootEnded() { Crucible.kick(0) }
            Deadlines.program(Int(core))                    // the earliest deadline of a wait, if any, wakes it
            arch_idle()                                     // a kick, the timer, or the end
            Crucible.stopTimer(); Kernel.expire(Int(core))
        }
    }
    if Crucible.timerArmed { _ = Smp.add(Smp.timers, 1) }
    Crucible.stopTimer()
    if end == Smp.done { _ = Smp.add(Smp.exited, 1) }
}

/// Userboot's other cores: a trap frame each, then cores 1 to `cores - 1` leave their idle loop for `athanorCoreLoop`. `false` when a frame is missing.
func userCoresStart(_ cores: UInt64) -> Bool {
    guard cores > 1 else { return true }
    var c: UInt64 = 1
    while c < cores {
        guard let f = FrameTable.alloc() else { while c > 1 { c -= 1; FrameTable.free(Smp.load(Smp.frames + c)) }; return false }
        Smp.store(Smp.frames + c, f)
        c += 1
    }
    Smp.store(Smp.done, 0); Smp.store(Smp.exited, 0); Smp.store(Smp.timers, 0)
    Smp.store(Smp.cores, cores)
    Smp.store(Smp.go, 1)
    c = 1
    while c < cores { Crucible.kick(Int(c)); c += 1 }
    return true
}

/// The end of userboot's run: the other cores leave `athanorCoreLoop` (each has its timer off when it does), and their frames go.
func userCoresStop(_ cores: UInt64) {
    guard cores > 1 else { return }
    Smp.store(Smp.done, 1)
    var c: UInt64 = 1
    while c < cores { Crucible.kick(Int(c)); c += 1 }
    while Smp.load(Smp.exited) < cores - 1 { Crucible.relax() }                // a core on its way out may be waiting for this one's flush
    Smp.store(Smp.go, 0)
    c = 1
    while c < cores { FrameTable.free(Smp.load(Smp.frames + c)); c += 1 }
}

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
    Crucible.writeWord(frame + arch_mc_hz_offset(), loaderWord(7))                    // the TSC's rate, for the program's deadline
    guard let dobj = Arena.allocate(Kernel.arena(.domain), data: dom),
          let dhandle = CapTable.install(Domain.capTable(dom), kind: .domain, index: dobj.index, objectGeneration: dobj.generation, rights: .manage),
          let sched = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0),
          let boot = Thread.create(domain: dom, sched: sched, entry: at, sp: 0, arg: dhandle.raw, core: 0), Kernel.register(boot) else { fail("boot thread"); return }
    var c: UInt64 = 0
    while c < started {                                      // a frame for each core's trap
        guard let f = FrameTable.alloc() else { fail("frames"); return }
        Smp.store(Smp.frames + c, f)
        c += 1
    }
    Smp.store(Smp.done, 0); Smp.store(Smp.exited, 0); Smp.store(Smp.timers, 0); Smp.store(Smp.reported, 0)
    Smp.store(Smp.cores, started)
    Scheduler.enqueue(boot, on: 0)
    Crucible.startLapic()
    abiMode = 3
    Smp.store(Smp.go, 1)
    c = 1
    while c < started { Crucible.kick(Int(c)); c += 1 }
    athanorCoreLoop(0, until: Smp.reported)                  // the boot core is a core like the others until the boot thread reports
    // The boot thread reported: let the other cores finish and say what they found.
    Smp.store(Smp.done, 1)
    c = 1
    while c < started { Crucible.kick(Int(c)); c += 1 }
    while Smp.load(Smp.exited) < started - 1 { arch_pause() }
    abiMode = 0
    Smp.store(Smp.go, 0)
    Crucible.activateBoot()
    let exits = Kernel.exits
    var everyCoreRan = true
    c = 0
    while c < started { let n = Scheduler.switches(Int(c)); if n == 0 { everyCoreRan = false }; c += 1 }
    let timersArmed = Smp.load(Smp.timers)
    let passedInEL0 = threadPassed
    console {                                                  // before the records go
        putsRaw("athanor:   switches per core:")
        var k: UInt64 = 0
        while k < started { putsRaw(" "); putDecRaw(Scheduler.switches(Int(k))); k += 1 }
        putsRaw("\n")
    }
    c = 0
    while c < started { FrameTable.free(Smp.load(Smp.frames + c)); c += 1 }
    SchedContext.release(sched)
    Kernel.teardown()
    Scheduler.shutdown()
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
