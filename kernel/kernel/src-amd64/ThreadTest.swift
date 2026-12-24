// [BM] The first threads on amd64: the boot core runs a Domain's threads on its run queue, as src/ThreadTest.swift does on arm64, with the
// LAPIC timer in place of the generic timer. The program is arch/amd64/thread_test.S. The kernel reports from state: preemptions taken,
// exits, fault kills, frames. `abiMode` 3 routes the program's calls, faults and the timer here; the program's report call (0xff) ends the run.
import KernelC

nonisolated(unsafe) var threadPassed: UInt64 = 0
nonisolated(unsafe) var threadTotal: UInt64 = 0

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
    guard let dobj = Arena.allocate(Kernel.arena(.domain), data: dom),
          let dhandle = CapTable.install(Domain.capTable(dom), kind: .domain, index: dobj.index, objectGeneration: dobj.generation, rights: .manage),
          let sched = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0),
          let boot = Thread.create(domain: dom, sched: sched, entry: at, sp: 0, arg: dhandle.raw, core: 0) else { fail("boot thread"); return }
    Scheduler.enqueue(boot, on: 0)
    guard let frameMem = FrameTable.alloc() else { fail("frame"); return }
    Crucible.startLapic()
    abiMode = 3
    guard Kernel.begin(core: 0, frame: frameMem) == .resume else { fail("begin"); return }
    armSlice(0)
    arch_run_frame(frameMem)
    Crucible.stopTimer()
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

/// The traps while abiMode is 3: the timer ends the slice, a call or a fault goes to the core's kernel.
func threadTrap(_ frame: UInt64, vector: UInt64) {
    let core = Crucible.currentCore
    if vector == Crucible.timerVector {
        Crucible.stopTimer(); Crucible.endOfInterrupt()
        if Kernel.enter(core: core, cause: .tick, frame: frame) == .resume { armSlice(core) } else { arch_leave_user() }
        return
    }
    let cause: Cause
    if vector == Crucible.kickVector {
        cause = .kick
    } else if vector == 0x100 {
        if Crucible.callNumber(frame) == 0xff {               // the test's own report: not a kernel call
            threadPassed = Crucible.argument(frame, 0); threadTotal = Crucible.argument(frame, 1)
            if Smp.load(Smp.go) == 1 {                          // the several-core run: the boot core is waiting for this, in its own loop
                Smp.store(Smp.reported, 1)
                Crucible.kick(0)
            }
            Crucible.stopTimer()
            arch_leave_user()
        }
        cause = .call
    } else if vector == 14 {
        let error = Crucible.readWord(frame + 16 * 8)
        cause = .fault(address: arch_cr2(), write: error & 2 != 0, translation: error & 1 == 0, syndrome: error)
    } else if vector < 32, Crucible.readWord(frame + 18 * 8) & 3 == 3 {
        // Any other exception in user mode (a general-protection fault: an `in` or `out` on a port the domain was not given; an invalid opcode, a
        // divide error) is the thread's fault, never the kernel's: a permission fault at its pc, the vector in syndrome bits 32 and up, the error code below.
        cause = .fault(address: Crucible.readWord(frame + 17 * 8), write: false, translation: false, syndrome: vector << 32 | Crucible.readWord(frame + 16 * 8) & 0xffff_ffff)
    } else { unexpectedTrap(frame) }
    let before = Scheduler.current(core)                 // a call or a filled fault leaves the slice running: the timer is not re-armed
    guard Kernel.enter(core: core, cause: cause, frame: frame) == .resume else { Crucible.stopTimer(); arch_leave_user() }
    if Scheduler.current(core) != before { armSlice(core) }
}
