// [BM] Deadlines on the host (the clock is a variable): a wait ends at its time with TimedOut, or earlier by a wake, exactly once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct DeadlineTests {
        static func tick(_ core: Int) { Crucible.hostCore = core; Kernel.expire(core) }

        /// The count a timer is set to is the first one whose time, as the clock tells it (rounded down), is not before the deadline.
        @Test func theTimersCountIsTheFirstNotBeforeTheDeadline() {
            func told(_ count: UInt64, _ hz: UInt64) -> UInt64 { count / hz * 1_000_000_000 + count % hz * 1_000_000_000 / hz }
            for hz: UInt64 in [24_000_000, 62_500_000, 999_999_937, 1_000_000_000, 2_419_200_000, 5_700_000_001] {
                for at: UInt64 in [1, 2, 16, 41, 42, 999_999_999, 1_000_000_000, 1_000_000_001, 2_147_483_648, 86_400_000_000_007, 31_536_000_123_456_789] {
                    let count = Deadlines.count(atNanoseconds: at, hz: hz)
                    #expect(told(count, hz) >= at && told(count - 1, hz) < at, "\(at) ns at \(hz) Hz")
                }
                #expect(Deadlines.count(atNanoseconds: 0, hz: hz) == 0)
            }
        }

        /// A deadline whose count does not fit 64 bits is set to the last count, not to one that wrapped round into the past.
        @Test func aDeadlinePastTheCountersEndIsItsLastCount() {
            let last = UInt64.max
            for at in [last, last - 1] { #expect(Deadlines.count(atNanoseconds: at, hz: 1_000_000_000) == at) }                 // exact: a tick is a nanosecond
            #expect(Deadlines.count(atNanoseconds: last, hz: 2_419_200_000) == last)                                            // the seconds' product does not fit
            #expect(Deadlines.count(atNanoseconds: 9_223_372_036_999_999_999, hz: 2_000_000_000) == last)                       // the product fits, the sum does not
            #expect(Deadlines.count(atNanoseconds: last, hz: 24_000_000) == 442_721_857_769_029_239)                            // both fit: exact, rounded up
        }

        @Test func aSignalWaitEndsAtItsDeadlineAndNotBefore() throws {
            let w = IpcTests.world()
            let s = SignalTests.make(w)
            Crucible.clock = 10_000
            #expect(IpcTests.client(w, .signalWait, s, 1, 12_000) == .idle && Thread.state(w.client) == .blocked)
            #expect(Deadlines.waiting(1) == 1 && Deadlines.earliest(1) == 12_000)
            Crucible.clock = 11_999; Self.tick(1)
            #expect(Thread.state(w.client) == .blocked)                                              // not yet
            Crucible.clock = 12_000; Self.tick(1)
            #expect(Thread.state(w.client) == .ready && Deadlines.waiting(1) == 0)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.timedOut.rawValue))
            Self.tick(1)                                                                              // a second pass finds nothing
            #expect(IpcTests.server(w, .signalRaise, s, 1) == .resume)                                // and no waiter is left in the signal
            #expect(IpcTests.client(w, .signalWait, s, 1, 1) == .resume && Crucible.readWord(w.fc + 8) == 1)
        }

        @Test func aWakeBeforeTheDeadlineTakesTheEntryOff() throws {
            let w = IpcTests.world()
            let s = SignalTests.make(w)
            Crucible.clock = 10_000
            #expect(IpcTests.client(w, .signalWait, s, 1, 50_000) == .idle)
            #expect(IpcTests.server(w, .signalRaise, s, 1) == .resume)
            #expect(Deadlines.waiting(1) == 0 && Thread.state(w.client) == .ready)
            Crucible.clock = 60_000; Self.tick(1)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == 0 && Crucible.readWord(w.fc + 8) == 1)   // ok, not timed out
        }

        /// A deadline comes due on core 1 and its entry comes off (`due`); before the expiry ends the wait (`end`), a raise on core 0 wakes the
        /// thread, which runs and waits again on the same signal with a later deadline. The expiry must leave the new wait alone: no TimedOut
        /// before its time, and its entry stays where the next wake finds it (once erased, the entry stayed on the queue for the thread's next
        /// wait to link a second time, and the queue's walks looped with its lock held: a silent hang of every core).
        @Test func anExpiryThatLostTheRaceLeavesTheNextWaitAlone() throws {
            let w = IpcTests.world()
            let s = SignalTests.make(w)
            Crucible.clock = 10_000
            #expect(IpcTests.client(w, .signalWait, s, 1, 12_000) == .idle)
            Crucible.clock = 12_000
            Crucible.hostCore = 1
            let d = try #require(Deadlines.due(1, now: 12_000))                                     // core 1's expiry, as far as the entry
            #expect(d.thread == w.client && Deadlines.waiting(1) == 0)
            #expect(IpcTests.server(w, .signalRaise, s, 1) == .resume && Thread.state(w.client) == .ready)     // core 0 wins the race
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == 0)            // ok: the raise's bit
            #expect(IpcTests.client(w, .signalWait, s, 1, 50_000) == .idle)                       // waits again, on the same signal
            Deadlines.end(d)                                                                          // core 1's expiry goes on
            #expect(Thread.state(w.client) == .blocked)                                               // not ended: it is another wait
            #expect(Deadlines.waiting(1) == 1 && Deadlines.earliest(1) == 50_000 && Thread.waitCore(w.client) == 2)
            #expect(IpcTests.server(w, .signalRaise, s, 1) == .resume && Thread.state(w.client) == .ready)
            #expect(Deadlines.waiting(1) == 0)                                                        // the wake took the entry off
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == 0 && Crucible.readWord(w.fc + 8) == 1)
        }

        @Test func aDeadlineAlreadyPastDoesNotSleep() throws {
            let w = IpcTests.world()
            let s = SignalTests.make(w)
            Crucible.clock = 10_000
            #expect(IpcTests.client(w, .signalWait, s, 1, 9_000) == .resume && Crucible.readWord(w.fc) == UInt64(Status.timedOut.rawValue))
            #expect(Deadlines.waiting(1) == 0)
        }

        @Test func aCallAndAReceiveEndAtTheirDeadlines() throws {
            let w = IpcTests.world()
            Crucible.clock = 10_000
            IpcTests.put(w, w.base, [1])
            #expect(IpcTests.client(w, .ipcCall, w.badge, w.base, 1, 5, 1, 20_000) == .idle)          // a5: the deadline
            Crucible.clock = 20_000; Self.tick(1)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.timedOut.rawValue))
            #expect(Ipc.queued(Arena.data(Kernel.arena(.endpoint), Handle(raw: w.endpoint).slot)) == 0)   // it left the queue
            Crucible.clock = 30_000
            #expect(IpcTests.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8, 40_000) == .idle)      // a3: the deadline
            Crucible.clock = 40_001; Self.tick(0)
            Crucible.hostCore = 0
            #expect(Kernel.begin(core: 0, frame: w.fs) == .resume && Crucible.readWord(w.fs) == UInt64(Status.timedOut.rawValue))
            // a call arriving now finds no receiver waiting (it was cancelled), and queues
            #expect(IpcTests.client(w, .ipcCall, w.badge, w.base, 1, 5, 1) == .idle)
        }

        @Test func theTimerIsSetToTheSoonerOfTheSliceAndTheDeadline() throws {
            let w = IpcTests.world()
            let s = SignalTests.make(w)
            Crucible.clock = 10_000
            Crucible.hostCore = 0; Deadlines.beginSlice(0, now: 10_000)
            let slice = Thread.slice(w.server) * Deadlines.sliceNanoseconds
            Deadlines.program(0); #expect(Crucible.timerAt == 10_000 + slice)
            #expect(IpcTests.client(w, .signalWait, s, 1, 10_000 + slice / 2) == .idle)
            Deadlines.program(1); #expect(Crucible.timerAt == 10_000 + slice / 2)                       // core 1 idles with only a deadline
        }
    
        /// The queue has no capacity: 200 waits on one core (more than the 80 it once held) are all entered, the earliest is first whatever
        /// order they came in, any one comes off alone, and the expiry takes exactly those that are due.
        @Test func oneCoreHoldsManyWaitsInDeadlineOrder() throws {
            let d = SchedulerTests.world()
            let s = SchedContext.create(kind: .fixed, priority: 5, quantum: 2, budget: 0, period: 0)!
            var threads: [UInt64] = []
            for i in 0..<200 {
                let t = SchedulerTests.thread(d, sched: s)
                let deadline = UInt64(1_000 + (i * 7919) % 200 * 10)                                  // 1000 to 2990, in a scrambled order
                Deadlines.add(2, t, deadline: deadline, kind: .none, index: 0, generation: 0)
                threads.append(t)
            }
            #expect(Deadlines.waiting(2) == 200 && Deadlines.earliest(2) == 1_000)
            Deadlines.remove(threads[0])                                                              // its deadline was 1000: the first goes
            #expect(Deadlines.waiting(2) == 199 && Deadlines.earliest(2) == 1_010)
            Deadlines.remove(threads[0])                                                              // a second remove does nothing
            #expect(Deadlines.waiting(2) == 199)
            Deadlines.expire(2, now: 1_500)                                                           // 1010 to 1500: 50 due
            #expect(Deadlines.waiting(2) == 149 && Deadlines.earliest(2) == 1_510)
            #expect(Deadlines.take(threads[1]) && !Deadlines.take(threads[1]))                        // one taker only
            Deadlines.expire(2, now: 10_000)
            #expect(Deadlines.waiting(2) == 0 && Deadlines.earliest(2) == 0)
        }

        /// Equal deadlines end in the order they were entered.
        @Test func equalDeadlinesKeepTheirOrder() throws {
            let d = SchedulerTests.world()
            let a = SchedulerTests.thread(d), b = SchedulerTests.thread(d), c = SchedulerTests.thread(d)
            Deadlines.add(0, a, deadline: 500, kind: .none, index: 0, generation: 0)
            Deadlines.add(0, b, deadline: 500, kind: .none, index: 0, generation: 0)
            Deadlines.add(0, c, deadline: 400, kind: .none, index: 0, generation: 0)
            Deadlines.remove(c)
            #expect(Deadlines.take(a) && Deadlines.earliest(0) == 500 && Deadlines.waiting(0) == 1)
            #expect(Deadlines.take(b) && Deadlines.waiting(0) == 0)
        }
    }
}
