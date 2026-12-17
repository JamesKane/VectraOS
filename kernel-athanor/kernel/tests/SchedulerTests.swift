// [BM] Run queues, slices and budgets on the development host, with virtual cores a test moves between.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SchedulerTests {
        static func world() -> UInt64 {            // the domain record the threads belong to
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            Crucible.hostCore = 0
            #expect(Scheduler.boot(cores: Crucible.coreCount))
            return Domain.create()!
        }
        static func thread(_ d: UInt64, priority: UInt64 = 10, quantum: UInt64 = 5, budget: UInt64 = 0, period: UInt64 = 0, sched: UInt64? = nil) -> UInt64 {
            let s = sched ?? SchedContext.create(kind: .fixed, priority: priority, quantum: quantum, budget: budget, period: period)!
            return Thread.create(domain: d, sched: s, entry: 0x10000, sp: 0x20000, arg: 7, core: 0)!
        }

        @Test func aNewThreadStartsWithItsFirstRegisters() throws {
            let d = Self.world(); let t = Self.thread(d)
            #expect(Thread.state(t) == .created)
            let r = Thread.registers(t)
            #expect(Crucible.readWord(r) == 7 && Crucible.readWord(r + 31 * 8) == 0x20000 && Crucible.readWord(r + 32 * 8) == 0x10000)
            #expect(Scheduler.start(t) && !Scheduler.start(t))                       // started once
        }

        @Test func theHighestPriorityRunsFirstAndEqualOnesTakeTurns() throws {
            let d = Self.world()
            let lo = Self.thread(d, priority: 3), a = Self.thread(d, priority: 9), b = Self.thread(d, priority: 9)
            for t in [lo, a, b] { Scheduler.enqueue(t, on: 0) }
            #expect(Scheduler.queued(0) == 3)
            #expect(Scheduler.pickNext(0) == a)
            Scheduler.leave(0, requeue: true, ticks: 5)                                // a's quantum is up: back at the tail
            #expect(Scheduler.pickNext(0) == b)
            Scheduler.leave(0, requeue: true, ticks: 5)
            #expect(Scheduler.pickNext(0) == a)                                        // a and b take turns; lo waits
            Scheduler.leave(0, requeue: false, as: .exited, ticks: 1)
            Scheduler.leave(0, requeue: false, as: .exited, ticks: 0)
            #expect(Scheduler.pickNext(0) == b)
            Scheduler.leave(0, requeue: false, as: .exited, ticks: 1)
            #expect(Scheduler.pickNext(0) == lo)
            Scheduler.leave(0, requeue: false, as: .exited, ticks: 1)
            #expect(Scheduler.pickNext(0) == nil && Scheduler.isIdle(0))
        }

        @Test func aBlockedThreadWakesOnceOnACore() throws {
            let d = Self.world(); let t = Self.thread(d)
            Scheduler.enqueue(t, on: 1)
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) == t)
            Scheduler.leave(1, requeue: false, ticks: 2)                               // it blocks
            #expect(Thread.state(t) == .blocked && Scheduler.pickNext(1) == nil)
            Crucible.hostCore = 2
            Crucible.kicks = []
            #expect(Scheduler.wake(t) && !Scheduler.wake(t))                           // woken once; a second wake is refused
            #expect(Thread.state(t) == .ready && Scheduler.queued(1) == 1)             // back where it ran (that core is idle)
            #expect(Crucible.kicks == [1])                                             // and its core was told
            #expect(Scheduler.pickNext(1) == t)
        }

        @Test func aMoreImportantWakeKicksABusyCore() throws {
            let d = Self.world()
            let low = Self.thread(d, priority: 2), high = Self.thread(d, priority: 200)
            Scheduler.enqueue(low, on: 1); Crucible.hostCore = 1; _ = Scheduler.pickNext(1)
            Crucible.hostCore = 0; Crucible.kicks = []
            Scheduler.enqueue(high, on: 1)
            #expect(Crucible.kicks == [1])                                             // core 1 runs something less important
            let other = Self.thread(d, priority: 1); Crucible.kicks = []
            Scheduler.enqueue(other, on: 1)
            #expect(Crucible.kicks.isEmpty)                                            // a less important one does not interrupt it
        }

        @Test func placementSpreadsNewThreads() throws {
            let d = Self.world()
            var used = Set<Int>()
            for _ in 0..<4 { let t = Self.thread(d); #expect(Scheduler.start(t)); used.insert(Thread.lastCore(t)) }
            #expect(used.count == Crucible.coreCount)                                  // one on each core
        }

        @Test func aBudgetIsTakenInSlicesAndNeverOverrun() throws {
            let d = Self.world()
            let s = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 25, period: 100)!
            let t = Self.thread(d, sched: s)
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t && Thread.slice(t) == 10)               // 25 -> 15
            Scheduler.leave(0, requeue: true, ticks: 4)                                // used 4: 6 go back, 21 left
            #expect(SchedContext.remaining(s) == 21)
            #expect(Scheduler.pickNext(0) == t); Scheduler.leave(0, requeue: true, ticks: 10)    // 11
            #expect(Scheduler.pickNext(0) == t); Scheduler.leave(0, requeue: true, ticks: 10)    // 1
            #expect(Scheduler.pickNext(0) == t && Thread.slice(t) == 1)                // a short slice: what is left
            #expect(SchedContext.remaining(s) == 0)
            Scheduler.leave(0, requeue: true, ticks: 1)
            #expect(Scheduler.pickNext(0) == nil)                                      // throttled, parked, the core idles
            #expect(Thread.state(t) == .blocked && SchedContext.throttles(s) == 1 && SchedContext.remaining(s) == 0)
            SchedContext.refill(s, now: 100)                                           // the refill releases it
            #expect(Scheduler.releaseThrottled(t) && Scheduler.pickNext(0) == t)
            #expect(SchedContext.remaining(s) == 15)
        }

        @Test func aBadContextIsRefused() {
            _ = Self.world()
            #expect(SchedContext.create(kind: .fixed, priority: 256, quantum: 1, budget: 0, period: 0) == nil)
            #expect(SchedContext.create(kind: .fixed, priority: 1, quantum: 0, budget: 0, period: 0) == nil)
            #expect(SchedContext.create(kind: .fixed, priority: 1, quantum: 1, budget: 5, period: 0) == nil)     // a budget needs a period
        }
    }
}
