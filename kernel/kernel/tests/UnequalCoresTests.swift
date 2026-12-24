// [BM] Fast and slow cores: whom a real-time thread waits behind, and what a core with nothing to run may take from another.
import Testing
@testable import AthanorCore

extension Core.SchedulerTests {
    /// Core 0 is slow, 1 to 3 are fast.
    static func oneSlow() -> UInt64 {
        let d = world()
        Crucible.slowCores = [0]
        for c in 0..<Crucible.coreCount { Crucible.hostCore = c; Scheduler.join(c) }
        Crucible.hostCore = 0; Crucible.slowCores = []; Crucible.kicks = []
        return d
    }
    static func ordinary(_ d: UInt64) -> UInt64 { thread(d, sched: context(.timeshare, priority: 5)) }
    static func realTime(_ d: UInt64) -> UInt64 { thread(d, sched: context(.fixed, priority: 8)) }
    static func run(_ t: UInt64, on c: Int) { Crucible.hostCore = c; Scheduler.enqueue(t, on: c); #expect(Scheduler.pickNext(c) == t) }

    /// Core 1 has the fewest threads, but runs an equal; on 2 and 3, with a thread queued behind a less important one, it runs at once.
    @Test func aRealTimeThreadGoesWhereItRunsAtOnce() throws {
        let d = Self.oneSlow()
        Self.run(Self.realTime(d), on: 1)
        for c in 2...3 { Self.run(Self.ordinary(d), on: c); Scheduler.enqueue(Self.ordinary(d), on: c) }
        let t = Self.realTime(d)
        Thread.setLastCore(t, 1); Crucible.hostCore = 1; Crucible.kicks = []
        let c = Scheduler.place(t)
        #expect(c == 2)
        Scheduler.enqueue(t, on: c)
        #expect(Crucible.kicks == [2])
    }

    /// A slice ends with nothing else queued: the core goes on with the thread. No idle core is told, and one that looks just then takes nothing.
    @Test func aSliceEndDoesNotGiveALoneThreadAway() throws {
        let d = Self.oneSlow(), t = Self.ordinary(d)
        Self.run(t, on: 1)
        for c in 2...3 { Self.run(Self.ordinary(d), on: c) }
        Crucible.hostCore = 1; Crucible.kicks = []
        Scheduler.leave(1, requeue: true, ticks: 5)
        #expect(Crucible.kicks == [])
        Crucible.hostCore = 0
        #expect(Scheduler.pickNext(0) == nil)
        Crucible.hostCore = 1
        #expect(Scheduler.pickNext(1) == t && Scheduler.stolen(1) == 0)
    }

    /// The longest queue holds only real-time threads, which a slow core may not take: it looks at the others.
    @Test func aSlowCoreLooksPastAQueueOfRealTimeThreads() throws {
        let d = Self.oneSlow()
        Self.run(Self.realTime(d), on: 1)
        for _ in 0..<2 { Scheduler.enqueue(Self.realTime(d), on: 1) }
        Self.run(Self.ordinary(d), on: 2)
        let waiting = Self.ordinary(d)
        Scheduler.enqueue(waiting, on: 2)
        Crucible.hostCore = 0
        #expect(Scheduler.pickNext(0) == waiting)
    }
}
