// [BM] A scheduling context's record lasts as long as anything is charged to it. It belongs to the domain that made it, whose sweep ends it
// while a thread of another domain may still run on it, or a killed one has not left its core yet.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SchedContextTests {
        static func boot() -> UInt64 { KernelTests.boot().domain }

        @Test func aContextThatEndsUnderItsRunningThreadLastsUntilTheThreadHasGone() throws {
            let d = Self.boot()
            let s = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 25, period: 100)!
            let t = Thread.create(domain: d, sched: s, entry: 0x10000, sp: 0, arg: 0, core: 0)!
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t)
            SchedContext.release(s)                                                      // its maker's sweep
            #expect(FrameTable.state(of: s) == .allocated)
            Scheduler.leave(0, requeue: false, as: .exited, ticks: 4)                     // killed: the slice goes back
            #expect(FrameTable.state(of: s) == .allocated && SchedContext.remaining(s) == 21)
            Thread.release(t)
            #expect(FrameTable.state(of: s) == .free && FrameTable.state(of: t) == .free)
        }

        @Test func aBindGivesTheOldContextUpAndTheSliceKeepsItUntilItEnds() throws {
            let d = Self.boot()
            let a = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 25, period: 100)!
            let b = SchedContext.create(kind: .fixed, priority: 7, quantum: 10, budget: 0, period: 0)!
            let t = Thread.create(domain: d, sched: a, entry: 0x10000, sp: 0, arg: 0, core: 0)!
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t)
            SchedContext.release(a)
            Scheduler.bind(t, to: b)
            #expect(FrameTable.state(of: a) == .allocated)                                // the slice it runs came from it
            Scheduler.leave(0, requeue: true, ticks: 10)
            #expect(FrameTable.state(of: a) == .free && Thread.queuedLevel(t) == 7)
            Scheduler.bind(t, to: b)                                                     // the same one again: counted once
            #expect(Scheduler.pickNext(0) == t)
            Scheduler.leave(0, requeue: false, as: .exited, ticks: 1)
            Thread.release(t)
            #expect(FrameTable.state(of: b) == .allocated)
            SchedContext.release(b)
            #expect(FrameTable.state(of: b) == .free)
        }

        /// A self-test stops the kernel with its thread still running: what the thread held of the context goes with its record.
        @Test func aThreadReleasedAsItRunsGivesItsSliceUpToo() throws {
            let d = Self.boot()
            let s = SchedContext.create(kind: .fixed, priority: 5, quantum: 10, budget: 0, period: 0)!
            let t = Thread.create(domain: d, sched: s, entry: 0x10000, sp: 0, arg: 0, core: 0)!
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t)
            SchedContext.release(s); Thread.setState(t, .exited); Thread.release(t)
            #expect(FrameTable.state(of: s) == .free && FrameTable.state(of: t) == .free)
        }
    }
}
