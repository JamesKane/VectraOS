// [BM] Deadlines on the host (the clock is a variable): a wait ends at its time with TimedOut, or earlier by a wake, exactly once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct DeadlineTests {
        static func tick(_ core: Int) { Crucible.hostCore = core; Kernel.expire(core) }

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
    }
}
