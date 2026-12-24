// [BM] The trap upcall on the host: a frame is plain memory, the "timer" is a call to `enter` with `.tick`.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct KernelTests {
        static func boot(pool: UInt64? = nil) -> (domain: UInt64, frame: UInt64) {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot(pool: pool)
            for c in 0..<Crucible.coreCount { Crucible.hostCore = c; Crucible.activateBoot() }
            Crucible.rootsFreedInUse = 0
            Crucible.hostCore = 0
            #expect(Scheduler.boot(cores: Crucible.coreCount)); #expect(Kernel.boot())
            return (Domain.create()!, FrameTable.alloc()!)
        }
        static func make(_ d: UInt64, priority: UInt64 = 5, arg: UInt64) -> UInt64 {
            let s = SchedContext.create(kind: .fixed, priority: priority, quantum: 4, budget: 0, period: 0)!
            let t = Thread.create(domain: d, sched: s, entry: 0x10000 + arg, sp: 0x20000, arg: arg, core: 0)!
            #expect(Scheduler.start(t)); return t
        }
        static func makeOn0(_ d: UInt64, priority: UInt64 = 5, arg: UInt64) -> UInt64 {
            let s = SchedContext.create(kind: .fixed, priority: priority, quantum: 4, budget: 0, period: 0)!
            let t = Thread.create(domain: d, sched: s, entry: 0x10000 + arg, sp: 0x20000, arg: arg, core: 0)!
            Scheduler.enqueue(t, on: 0); return t
        }
        static func call(_ frame: UInt64, _ n: Call, _ a: UInt64...) {
            Crucible.writeWord(frame + 8 * 8, UInt64(n.rawValue))
            for (i, v) in a.enumerated() { Crucible.writeWord(frame + UInt64(i) * 8, v) }
        }

        @Test func exitThenTheOtherRuns() throws {
            let (d, f) = Self.boot()
            let a = Self.make(d, arg: 1)
            let core = Thread.lastCore(a)
            Crucible.hostCore = core
            #expect(Kernel.begin(core: core, frame: f) == .resume)
            #expect(Crucible.readWord(f) == 1 && Crucible.readWord(f + 32 * 8) == 0x10001)          // thread a's registers are the frame
            Crucible.writeWord(f, 77)                                                                 // a runs and changes x0
            Self.call(f, .threadExit, 0x55)
            #expect(Kernel.enter(core: core, cause: .call, frame: f) == .idle)                        // nothing else is ready
            #expect(Thread.state(a) == .exited && Thread.exitCode(a) == 0x55 && Kernel.exits == 1)
        }

        @Test func preemptionSavesTheRegistersAndTheNextOneRuns() throws {
            let (d, f) = Self.boot()
            let a = Self.makeOn0(d, arg: 1), b = Self.makeOn0(d, arg: 2)
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Crucible.readWord(f) == 1)
            Crucible.writeWord(f + 5 * 8, 555)                                                          // a has run: x5 changed
            #expect(Kernel.enter(core: 0, cause: .tick, frame: f) == .resume)
            #expect(Crucible.readWord(f) == 2 && Crucible.readWord(f + 5 * 8) == 0)                     // b's registers
            #expect(Crucible.readWord(Thread.registers(a) + 5 * 8) == 555 && Thread.state(a) == .ready)   // a's were kept
            #expect(Kernel.enter(core: 0, cause: .tick, frame: f) == .resume && Crucible.readWord(f) == 1 && Crucible.readWord(f + 5 * 8) == 555)
            #expect(Kernel.preemptions == 2 && Thread.state(b) == .ready)
            #expect(Crucible.activeRoot == Domain.root(d))
        }

        /// A kick (another core asked this one to look again): with nothing more important queued the thread goes on; a more important
        /// thread queued here takes the core at once; a stopped thread parks; a killed one ends; an idle core picks what was queued for it.
        @Test func aKickActsOnWhatChangedAtOnce() throws {
            let (d, f) = Self.boot()
            let a = Self.makeOn0(d, priority: 5, arg: 1)
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Scheduler.current(0) == a)
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == a)       // nothing outranks it
            let same = Self.makeOn0(d, priority: 5, arg: 2)
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == a)       // an equal one waits for the slice
            let high = Self.makeOn0(d, priority: 9, arg: 3)
            Crucible.writeWord(f + 5 * 8, 777)
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == high && Crucible.readWord(f) == 3)
            #expect(Thread.state(a) == .ready && Crucible.readWord(Thread.registers(a) + 5 * 8) == 777)          // a's registers were kept
            _ = Thread.addStop(high, 1)
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Thread.blockedOn(high) == Scheduler.parked)   // stopped: parked
            #expect(Scheduler.current(0) == a || Scheduler.current(0) == same)
            Thread.setKilled(Scheduler.current(0))
            let victim = Scheduler.current(0)
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Thread.state(victim) == .exited)  // killed: ends, the other runs
            Thread.setKilled(Scheduler.current(0))
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .idle && Scheduler.current(0) == 0)          // the last one: the core idles
            let late = Self.makeOn0(d, priority: 5, arg: 4)
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == late && Crucible.readWord(f) == 4)
        }

        /// One core with a Line bound and `waiter` asleep on it, `low` (priority 5) running: the interrupt's wake on this same core queues
        /// the waiter without a kick (enqueue kicks only other cores), so the machine's interrupt path enters the kernel as a kick.
        static func lineWaiter(waiterPriority: UInt64) throws -> (frame: UInt64, key: UInt64, low: UInt64, waiter: UInt64) {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            Crucible.hostCore = 0
            #expect(Scheduler.boot(cores: 1)); #expect(Kernel.boot())
            let d = Domain.create()!, f = FrameTable.alloc()!
            Domain.setAuthority(d, Domain.authorityHardware)
            let table = Domain.capTable(d)
            func call(_ a: UInt64...) -> SyscallResult {
                let p = a + [UInt64](repeating: 0, count: 6 - a.count)
                return Syscall.dispatch(table: table, arena: { Kernel.arena($0) }, number: UInt64(Call.lease.rawValue), p[0], p[1], p[2], p[3], p[4], p[5], domain: d)
            }
            let lease = call(0).r1
            let l = call(2, lease, 40, 1)
            #expect(l.status == .ok)
            let key = try #require(Lines.key(forNumber: 40))
            guard case .entry(let e) = CapTable.find(table, Handle(raw: l.r1), kind: .line, need: Rights(bits: 0)) else { throw LineMissing() }
            let rec = Arena.data(Kernel.arena(.line), e.index)
            let waiter = Self.makeOn0(d, priority: waiterPriority, arg: 1)
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Scheduler.current(0) == waiter)
            let low = Self.makeOn0(d, priority: 5, arg: 2)
            if case .blocked = Signals.wait(rec, index: e.index, generation: e.objectGeneration, mask: 1, deadline: 0, me: waiter, core: 0) {} else { Issue.record("not asleep") }
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == low && Crucible.readWord(f) == 2)
            return (f, key, low, waiter)
        }
        struct LineMissing: Error {}

        @Test func anInterruptThatWakesAHigherThreadOnItsCoreSwitchesToIt() throws {
            let (f, key, low, waiter) = try Self.lineWaiter(waiterPriority: 9)
            let before = Kernel.preemptions, kicks = Crucible.kicks.count
            Lines.fire(key: key)
            #expect(Thread.state(waiter) == .ready && Scheduler.outranked(0) && Scheduler.current(0) == low && Crucible.kicks.count == kicks)      // queued here, nobody kicked
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == waiter && Crucible.readWord(f) == 0)
            #expect(Crucible.readWord(f + 1 * 8) == 1 && Kernel.preemptions == before + 1 && Thread.state(low) == .ready)   // the wait's bits
        }

        @Test func anInterruptThatWakesAnEqualThreadLeavesTheSliceRunning() throws {
            let (f, key, low, waiter) = try Self.lineWaiter(waiterPriority: 5)
            let before = Kernel.preemptions
            Lines.fire(key: key)
            #expect(Thread.state(waiter) == .ready && !Scheduler.outranked(0))
            #expect(Kernel.enter(core: 0, cause: .kick, frame: f) == .resume && Scheduler.current(0) == low && Crucible.readWord(f) == 2)
            #expect(Kernel.preemptions == before)
        }

        /// One core: `waiter` makes a Signal and sleeps on it, then `low` (priority 5) raises it through the trap. The wake queues the
        /// waiter on this same core, so the call's return is where the core looks again.
        static func raiseWakesHere(waiterPriority: UInt64) -> (frame: UInt64, low: UInt64, waiter: UInt64) {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            Crucible.hostCore = 0
            #expect(Scheduler.boot(cores: 1)); #expect(Kernel.boot())
            let d = Domain.create()!, f = FrameTable.alloc()!
            let waiter = Self.makeOn0(d, priority: waiterPriority, arg: 1)                          // queued first: it runs first
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Scheduler.current(0) == waiter)
            let low = Self.makeOn0(d, priority: 5, arg: 2)
            Self.call(f, .signalCreate)
            #expect(Kernel.enter(core: 0, cause: .call, frame: f) == .resume && Crucible.readWord(f) == 0)
            let s = Crucible.readWord(f + 8)
            Self.call(f, .signalWait, s, 1, 0)
            #expect(Kernel.enter(core: 0, cause: .call, frame: f) == .resume && Scheduler.current(0) == low && Crucible.readWord(f) == 2)
            Self.call(f, .signalRaise, s, 1)
            return (f, low, waiter)
        }

        @Test func aCallThatWakesAHigherThreadOnItsCoreSwitchesToIt() throws {
            let (f, low, waiter) = Self.raiseWakesHere(waiterPriority: 9)
            let before = Kernel.preemptions
            #expect(Kernel.enter(core: 0, cause: .call, frame: f) == .resume && Scheduler.current(0) == waiter)
            #expect(Crucible.readWord(f) == 0 && Crucible.readWord(f + 8) == 1 && Kernel.preemptions == before + 1)      // the wait's status and bits
            #expect(Thread.state(low) == .ready && Crucible.readWord(Thread.registers(low)) == 0)                         // the raise's status, kept
        }

        @Test func aCallThatWakesAnEqualThreadOnItsCoreReturns() throws {
            let (f, low, waiter) = Self.raiseWakesHere(waiterPriority: 5)
            let before = Kernel.preemptions
            #expect(Kernel.enter(core: 0, cause: .call, frame: f) == .resume && Scheduler.current(0) == low && Crucible.readWord(f) == 0)
            #expect(Thread.state(waiter) == .ready && Kernel.preemptions == before)
        }

        @Test func aFaultThatCannotBeFilledEndsTheThread() throws {
            let (d, f) = Self.boot()
            let a = Self.make(d, arg: 1)
            let core = Thread.lastCore(a)
            Crucible.hostCore = core
            #expect(Kernel.begin(core: core, frame: f) == .resume)
            #expect(Kernel.enter(core: core, cause: .fault(address: 0xdead_0000, write: false), frame: f) == .idle)
            #expect(Thread.state(a) == .exited && Thread.exitCode(a) >> 48 == 0xfa17 && Kernel.faultKills == 1)
        }

        @Test func theThreadCallsThroughTheTrap() throws {
            let (d, f) = Self.boot()
            // the caller: a thread with a Domain handle and a scheduling context handle in its table
            let table = Domain.capTable(d)
            let o = Arena.allocate(Kernel.arena(.domain), data: d)!
            let dh = CapTable.install(table, kind: .domain, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.manage.bits))!
            let boot = Self.make(d, arg: 0)
            let core = Thread.lastCore(boot)
            Crucible.hostCore = core
            #expect(Kernel.begin(core: core, frame: f) == .resume)
            Self.call(f, .schedCreate, 0, 9, 4, 0, 0)
            #expect(Kernel.enter(core: core, cause: .call, frame: f) == .resume && Crucible.readWord(f) == 0)
            let sh = Crucible.readWord(f + 8)
            Self.call(f, .threadCreate, dh.raw, sh, 0x10000, 0x20000, 42)
            #expect(Kernel.enter(core: core, cause: .call, frame: f) == .resume && Crucible.readWord(f) == 0)
            let th = Crucible.readWord(f + 8)
            Self.call(f, .threadInfo, th)
            _ = Kernel.enter(core: core, cause: .call, frame: f)
            #expect(Crucible.readWord(f + 8) == ThreadState.created.rawValue)
            Self.call(f, .threadStart, th); _ = Kernel.enter(core: core, cause: .call, frame: f)
            #expect(Crucible.readWord(f) == 0)
            Self.call(f, .threadStart, th); _ = Kernel.enter(core: core, cause: .call, frame: f)
            #expect(Crucible.readWord(f) == UInt64(Status.invalid.rawValue))                         // started once
            Self.call(f, .threadCreate, dh.raw, th, 0x10000, 0x20000, 0); _ = Kernel.enter(core: core, cause: .call, frame: f)
            #expect(Crucible.readWord(f) == UInt64(Status.badHandle.rawValue))                       // a thread handle is not a scheduling context
            Self.call(f, .threadCreate, dh.raw, sh, 1 << 50, 0x20000, 0); _ = Kernel.enter(core: core, cause: .call, frame: f)
            #expect(Crucible.readWord(f) == UInt64(Status.invalid.rawValue))                         // an entry outside user space
            Self.call(f, .schedCreate, 2, 9, 4, 0, 0); _ = Kernel.enter(core: core, cause: .call, frame: f)
            #expect(Crucible.readWord(f) == UInt64(Status.unsupported.rawValue))                     // Deadline: not yet
        }
    }
}
