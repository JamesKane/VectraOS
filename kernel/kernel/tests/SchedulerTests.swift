// [BM] Run queues, slices and budgets on the development host, with virtual cores a test moves between.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SchedulerTests {
        static func world() -> UInt64 {            // the domain record the threads belong to
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            Crucible.slowCores = []; Crucible.hostCore = 0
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
            #expect(!Crucible.kicks.contains(1))                                       // a less important one does not interrupt it
        }

        /// A thread queued behind a running one, while another core is idle: the idle core is told, and its pick steals the work (an idle
        /// core arms no timer; without the kick it would sleep on while the queue waited).
        @Test func workQueuedBehindARunningThreadKicksAnIdleCore() throws {
            let d = Self.world()
            let running = Self.thread(d), queued = Self.thread(d)
            Scheduler.enqueue(running, on: 1); Crucible.hostCore = 1; #expect(Scheduler.pickNext(1) == running)
            Crucible.hostCore = 0; Crucible.kicks = []
            Scheduler.enqueue(queued, on: 1)
            #expect(Crucible.kicks == [2])                                             // core 0 is the one enqueuing; 2 is the first idle core
            Crucible.hostCore = 2
            #expect(Scheduler.pickNext(2) == queued && Scheduler.stolen(1) == 1)
        }

        /// Cores 0 to 2 are slow, 3 is fast.
        static func unequal() -> UInt64 {
            let d = world()
            Crucible.slowCores = [0, 1, 2]
            for c in 0..<Crucible.coreCount { Crucible.hostCore = c; Scheduler.join(c) }
            Crucible.hostCore = 0; Crucible.slowCores = []
            return d
        }
        static func context(_ kind: SchedKind, priority: UInt64 = 10) -> UInt64 { SchedContext.create(kind: kind, priority: priority, quantum: 5, budget: 0, period: 0)! }

        @Test func aThreadLeavesAnIdleSlowCoreForAnIdleFastOne() throws {
            let d = Self.unequal(), t = Self.thread(d, sched: Self.context(.timeshare))
            Thread.setLastCore(t, 1)
            #expect(Scheduler.place(t) == 3)
            Thread.setLastCore(t, 3)
            #expect(Scheduler.place(t) == 3)
            let busy = Self.thread(d, sched: Self.context(.timeshare))                 // the fast core runs something: an idle slow one is better
            Scheduler.enqueue(busy, on: 3); Crucible.hostCore = 3; #expect(Scheduler.pickNext(3) == busy); Crucible.hostCore = 0
            #expect(Scheduler.place(t) == 0)
            Thread.setLastCore(t, 1)
            #expect(Scheduler.place(t) == 1)                                           // and its last one of those
        }

        @Test func aRealTimeThreadGoesToTheFastCoreHoweverBusy() throws {
            let d = Self.unequal(), busy = Self.thread(d, sched: Self.context(.timeshare, priority: 5))
            Scheduler.enqueue(busy, on: 3); Crucible.hostCore = 3; #expect(Scheduler.pickNext(3) == busy); Crucible.hostCore = 0
            let t = Self.thread(d, sched: Self.context(.fixed, priority: 5))
            Thread.setLastCore(t, 1); Crucible.kicks = []
            #expect(Scheduler.place(t) == 3)
            Scheduler.enqueue(t, on: 3)
            #expect(Crucible.kicks == [])                                              // no slow core is told of it
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) == nil && Scheduler.stolen(3) == 0)          // or takes it
            let ordinary = Self.thread(d, sched: Self.context(.timeshare, priority: 3))
            Crucible.hostCore = 0
            Scheduler.enqueue(ordinary, on: 3)
            #expect(Crucible.kicks == [1])
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) == ordinary)                                 // the one below it, it takes
        }

        @Test func aSliceEndMovesAThreadOffASlowCore() throws {
            let d = Self.unequal(), t = Self.thread(d, sched: Self.context(.timeshare)), other = Self.thread(d, sched: Self.context(.timeshare))
            Scheduler.enqueue(t, on: 1); Crucible.hostCore = 1; #expect(Scheduler.pickNext(1) == t)
            Scheduler.leave(1, requeue: true, ticks: 5)
            #expect(Thread.lastCore(t) == 3 && Scheduler.queued(1) == 0)               // the fast core was idle
            Crucible.hostCore = 3; #expect(Scheduler.pickNext(3) == t)
            Scheduler.enqueue(other, on: 1); Crucible.hostCore = 1; #expect(Scheduler.pickNext(1) == other)
            Scheduler.leave(1, requeue: true, ticks: 5)
            #expect(Thread.lastCore(other) == 1)                                       // it isn't now, and an ordinary thread stays
            #expect(Scheduler.pickNext(1) == other)
            Scheduler.bind(other, to: Self.context(.fixed))
            Scheduler.leave(1, requeue: true, ticks: 5)
            #expect(Thread.lastCore(other) == 3)                                       // a real-time one doesn't
        }

        @Test func aMachineOfSlowCoresRunsRealTimeThreads() throws {
            let d = Self.world()
            Crucible.slowCores = [0, 1, 2, 3]
            for c in 0..<Crucible.coreCount { Crucible.hostCore = c; Scheduler.join(c) }
            Crucible.hostCore = 0; Crucible.slowCores = []
            let t = Self.thread(d, sched: Self.context(.fixed))
            Thread.setLastCore(t, 2)
            #expect(Scheduler.place(t) == 2)
            Scheduler.enqueue(t, on: 2); Crucible.hostCore = 2; #expect(Scheduler.pickNext(2) == t)
            Scheduler.leave(2, requeue: true, ticks: 5)
            #expect(Thread.lastCore(t) == 2)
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

        /// sched CONFIGURE: a queued thread moves to its context's new level, under its core's lock, ahead of what it was behind.
        @Test func configureMovesAQueuedThreadToItsNewLevel() throws {
            let (d, _) = KernelTests.boot()
            let low = SchedContext.create(kind: .fixed, priority: 3, quantum: 5, budget: 0, period: 0)!
            let a = Self.thread(d, sched: low), b = Self.thread(d, priority: 9), c = Self.thread(d, sched: low)
            for t in [a, b, c] { Scheduler.enqueue(t, on: 0) }
            let old = SchedContext.configure(low, kind: .timeshare, priority: 20, quantum: 5, budget: 0, period: 0)
            #expect(old == 3)
            SchedContext.unlockConfigure(low); for t in [a, b, c] { #expect(Kernel.register(t)) }; Scheduler.relevel(low, from: 3)
            #expect(Scheduler.queued(0) == 3)
            #expect(Scheduler.pickNext(0) == a); Scheduler.leave(0, requeue: false, ticks: 1)       // both moved, in their order
            #expect(Scheduler.pickNext(0) == c); Scheduler.leave(0, requeue: false, ticks: 1)
            #expect(Scheduler.pickNext(0) == b)
        }

        /// One core reconfigures a context, over and over, as the other runs its threads, blocks and wakes them and steals them from core to core: each ends at
        /// the last level, queued once.
        @Test func aReconfigureMeetsThreadsThatMove() throws {
            let (d, _) = KernelTests.boot()
            let s = SchedContext.create(kind: .fixed, priority: 3, quantum: 1, budget: 0, period: 0)!, n = 90
            let threads = (0..<n).map { _ in Self.thread(d, sched: s) }
            for (i, t) in threads.enumerated() { #expect(Kernel.register(t)); Scheduler.enqueue(t, on: i % 3) }
            Cores.touchFreeFrames()
            for round in 0..<30 {
                Cores.two { k in
                    for i in 0..<100 {
                        if k == 0 {
                            let old = SchedContext.configure(s, kind: .fixed, priority: UInt64(3 + (i + round) % 5), quantum: 1, budget: 0, period: 0)!
                            SchedContext.unlockConfigure(s); Scheduler.relevel(s, from: old)
                        } else {
                            let c = i % Scheduler.coreCount
                            guard let t = Scheduler.pickNext(c) else { continue }
                            Scheduler.leave(c, requeue: i % 3 != 0, ticks: 0)
                            if i % 3 == 0 { _ = Scheduler.wake(t) }
                        }
                    }
                }
                #expect((0..<Scheduler.coreCount).reduce(0) { $0 + Scheduler.queued($1) } == UInt64(n))
                #expect(threads.allSatisfy { Thread.state($0) == .ready && Thread.queuedLevel($0) == SchedContext.priority(s) })
            }
            var seen: [UInt64] = []
            for c in 0..<Scheduler.coreCount { while seen.count <= n, let t = Scheduler.pickNext(c) { seen.append(t); Scheduler.leave(c, requeue: false, ticks: 0) } }
            #expect(seen.count == n && Set(seen) == Set(threads))
        }

        /// CONFIGURE never refills: a larger budget keeps what remains, a smaller one cuts it; an unlimited context starts its new budget whole.
        @Test func configureNeverRefillsABudget() throws {
            let d = Self.world()
            let s = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 25, period: 100)!
            let t = Self.thread(d, sched: s)
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t); Scheduler.leave(0, requeue: false, ticks: 10)      // 15 left
            func set(_ budget: UInt64) { _ = SchedContext.configure(s, kind: .fixed, priority: 5, quantum: 10, budget: budget, period: budget == 0 ? 0 : 100); SchedContext.unlockConfigure(s) }
            set(40); #expect(SchedContext.remaining(s) == 15)
            set(6); #expect(SchedContext.remaining(s) == 6)
            set(30); #expect(SchedContext.remaining(s) == 6)
            set(0); set(12); #expect(SchedContext.remaining(s) == 12 && SchedContext.refillTime(s) == 0)
            #expect(SchedContext.configure(s, kind: .fixed, priority: 5, quantum: 0, budget: 0, period: 0) == nil)    // refused, and nothing taken
            #expect(SchedContext.budget(s) == 12)
        }

        /// sched BIND: a queued thread moves to its new context's level; a running one gives its slice back to the context it came from.
        @Test func bindMovesAThreadAndItsSliceGoesHome() throws {
            let d = Self.world()
            let budgeted = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 25, period: 100)!
            let high = SchedContext.create(kind: .fixed, priority: 40, quantum: 4, budget: 0, period: 0)!
            let t = Self.thread(d, sched: budgeted), other = Self.thread(d, priority: 20)
            Scheduler.enqueue(t, on: 0); Scheduler.enqueue(other, on: 0)
            Scheduler.bind(t, to: high)
            #expect(Scheduler.pickNext(0) == t && Thread.slice(t) == 4)                               // now above `other`, with high's quantum
            Scheduler.leave(0, requeue: true, ticks: 4)
            Scheduler.bind(t, to: budgeted)
            #expect(Scheduler.pickNext(0) == other); Scheduler.leave(0, requeue: false, ticks: 1)
            #expect(Scheduler.pickNext(0) == t && SchedContext.remaining(budgeted) == 15)            // a slice of 10 from the budget
            Scheduler.bind(t, to: high)                                                               // while it runs
            Scheduler.leave(0, requeue: true, ticks: 3)
            #expect(SchedContext.remaining(budgeted) == 22)                                           // 7 unused went back to where they came from
        }

        /// BIND releases a thread throttled under its old context, for the new one's budget to decide.
        @Test func bindReleasesAThrottledThread() throws {
            let d = Self.world()
            let tight = SchedContext.create(kind: .fixed, priority: 5, quantum: 1, budget: 1, period: 100)!
            let free = SchedContext.create(kind: .fixed, priority: 5, quantum: 1, budget: 0, period: 0)!
            let t = Self.thread(d, sched: tight)
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t); Scheduler.leave(0, requeue: true, ticks: 1)
            #expect(Scheduler.pickNext(0) == nil && Thread.blockedOn(t) == Scheduler.throttled && Deadlines.waiting(0) == 1)
            Scheduler.bind(t, to: free)
            #expect(Thread.state(t) == .ready && Deadlines.waiting(0) == 0)
            #expect(Scheduler.pickNext(0) == t)
        }

        /// sched YIELD: the caller goes to the back of its level, and only what it used of its slice is charged.
        @Test func yieldGoesToTheBackOfItsLevel() throws {
            let d = Self.world()
            let s = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 50, period: 100)!
            let a = Self.thread(d, sched: s), b = Self.thread(d, sched: s)
            Scheduler.enqueue(a, on: 0); Scheduler.enqueue(b, on: 0)
            #expect(Scheduler.pickNext(0) == a && SchedContext.remaining(s) == 40)
            Deadlines.beginSlice(0, now: 1_000_000)
            Scheduler.yield(0, now: 3_000_000)                                                         // 2 of 10 ticks used
            #expect(SchedContext.remaining(s) == 48 && Thread.state(a) == .ready)
            #expect(Scheduler.pickNext(0) == b)
            Scheduler.yield(0, now: 1_000_000)
            #expect(Scheduler.pickNext(0) == a)
        }

        @Test func aBadContextIsRefused() {
            _ = Self.world()
            #expect(SchedContext.create(kind: .fixed, priority: 256, quantum: 1, budget: 0, period: 0) == nil)
            #expect(SchedContext.create(kind: .fixed, priority: 1, quantum: 0, budget: 0, period: 0) == nil)
            #expect(SchedContext.create(kind: .fixed, priority: 1, quantum: 1, budget: 5, period: 0) == nil)     // a budget needs a period
            #expect(SchedContext.create(kind: .fixed, priority: 1, quantum: 1 << 32, budget: 0, period: 0) == nil)   // below 2^32 ticks
        }

        /// Two cores wake one blocked thread at once (its waker, and a kill or a resume that cannot know the waker came first): it is
        /// queued once, every time.
        @Test func twoWakesAtOnceQueueAThreadOnce() throws {
            let d = Self.world(); let t = Self.thread(d)
            Cores.touchFreeFrames()
            let wins: UInt64 = 0x3f00_1000
            Crucible.writeWord(wins, 0)
            Scheduler.enqueue(t, on: 0)
            var core = 0
            Crucible.hostCore = 0
            #expect(Scheduler.pickNext(0) == t)
            var rounds = 0, bad = 0
            while rounds < 2000 {
                Scheduler.leave(core, requeue: false, ticks: 0)                                    // it blocks where it ran
                Crucible.writeWord(wins, 0)
                Cores.two { _ in if Scheduler.wake(t) { Cores.count(wins) } }
                var queued: UInt64 = 0, c = 0
                while c < Scheduler.coreCount { queued += Scheduler.queued(c); c += 1 }
                if Crucible.readWord(wins) != 1 || queued != 1 { bad += 1; break }
                core = Thread.lastCore(t)
                if Scheduler.pickNext(core) != t { bad += 1; break }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 2000)
        }

        /// A core whose queue is empty takes the tail of the highest level of a busy core with a queue (the thread that would run there
        /// last); an idle core's queue is left alone (it was kicked and runs its own).
        @Test func anEmptyCoreStealsFromABusyOneOnly() throws {
            let d = Self.world()
            let a = Self.thread(d, priority: 10), b = Self.thread(d, priority: 10)
            Scheduler.enqueue(a, on: 0); Scheduler.enqueue(b, on: 0)                               // core 0 is idle: kicked, it runs them itself
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) == nil && Scheduler.stolen(0) == 0 && Scheduler.queued(0) == 2)
            Crucible.hostCore = 0
            #expect(Scheduler.pickNext(0) == a)                                                    // now core 0 is busy, with b queued
            let hi1 = Self.thread(d, priority: 12), hi2 = Self.thread(d, priority: 12), lo = Self.thread(d, priority: 3)
            for t in [hi1, hi2, lo] { Scheduler.enqueue(t, on: 0) }
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) == hi2)                                                  // the tail of core 0's highest level
            #expect(Thread.lastCore(hi2) == 1 && Thread.state(hi2) == .running && Scheduler.stolen(0) == 1 && Scheduler.queued(0) == 3)
            Crucible.hostCore = 0
            Scheduler.leave(0, requeue: true, ticks: 5)                                            // core 0 goes on with what it kept
            #expect(Scheduler.pickNext(0) == hi1)
        }

        /// A stolen thread goes through the pick like any other: one a kill marked while it was queued is discarded, never run.
        @Test func aStolenKilledThreadIsDiscarded() throws {
            let d = Self.world()
            let run = Self.thread(d), doomed = Self.thread(d)
            Scheduler.enqueue(run, on: 0); #expect(Scheduler.pickNext(0) == run)
            Scheduler.enqueue(doomed, on: 0)
            Thread.setKilled(doomed)
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) == nil && Thread.state(doomed) == .exited && Scheduler.stolen(0) == 1)
        }

        /// A start and a kill of one created thread on two cores at once: exactly one of them acts (it runs once, or ends once).
        @Test func aStartAndAKillOfACreatedThreadRaceOnce() throws {
            let d = Self.world()
            Cores.touchFreeFrames()
            let started: UInt64 = 0x3f00_1000
            var rounds = 0, bad = 0
            while rounds < 500 {
                let t = Self.thread(d)
                Crucible.writeWord(started, 0)
                Cores.two { k in if k == 0 { if Scheduler.start(t) { Cores.count(started) } } else { Threads.kill(t) } }
                let s = Thread.state(t)
                if Crucible.readWord(started) == 1 {
                    let c = Thread.lastCore(t)                                                     // queued: the pick discards it
                    if s != .ready || Scheduler.pickNext(c) != nil || Thread.state(t) != .exited { bad += 1; break }
                } else if s != .exited { bad += 1; break }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 500)
        }
    }
}
