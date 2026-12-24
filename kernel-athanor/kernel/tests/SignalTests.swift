// [BM] Signal, bit mode, on the host: the boot-style world of IpcTests (a server thread on core 0, a client on core 1).
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SignalTests {
        static func make(_ w: IpcTests.World) -> UInt64 {
            _ = IpcTests.server(w, .signalCreate)
            return Crucible.readWord(w.fs + 8)
        }

        @Test func raisedBitsAreTakenOnceAndWaitersSleepUntilARaise() throws {
            let w = IpcTests.world()
            let s = Self.make(w)
            #expect(Crucible.readWord(w.fs) == 0)
            #expect(IpcTests.client(w, .signalWait, s, 0x6, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))   // polling
            #expect(IpcTests.server(w, .signalRaise, s, 0x5) == .resume && Crucible.readWord(w.fs) == 0)
            #expect(IpcTests.client(w, .signalWait, s, 0x6, 0) == .resume && Crucible.readWord(w.fc + 8) == 0x4)          // bit 2 only
            #expect(IpcTests.client(w, .signalWait, s, 0x6, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))   // and it is gone
            // a sleeper
            #expect(IpcTests.client(w, .signalWait, s, 0x2, 0) == .idle && Thread.state(w.client) == .blocked)
            #expect(IpcTests.server(w, .signalRaise, s, 0x8) == .resume && Thread.state(w.client) == .blocked)           // not its bit
            Crucible.kicks = []
            #expect(IpcTests.server(w, .signalRaise, s, 0xa) == .resume && Thread.state(w.client) == .ready && Crucible.kicks == [1])
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == 0 && Crucible.readWord(w.fc + 8) == 0x2)
            // bit 3 stayed set (0x8 | 0xa = 0xa, minus the 0x2 taken)
            #expect(IpcTests.client(w, .signalWait, s, 0x8, 1) == .resume && Crucible.readWord(w.fc + 8) == 0x8)
        }

        /// `n` threads asleep on `s`, thread `k` for `mask(k)`, all of core 1.
        static func sleepers(_ w: IpcTests.World, _ s: UInt64, _ n: Int, mask: (Int) -> UInt64) -> [UInt64] {
            var all: [UInt64] = []
            for k in 0..<n {
                let t = k == 0 && Scheduler.current(1) == w.client ? w.client : Thread.create(domain: w.dom, sched: Thread.sched(w.server), entry: 0x10000, sp: 0, arg: 1, core: 1)!
                if t != w.client { #expect(Kernel.register(t)); Scheduler.enqueue(t, on: 1); Crucible.hostCore = 1; #expect(Kernel.begin(core: 1, frame: w.fc) == .resume) }
                #expect(IpcTests.client(w, .signalWait, s, mask(k), 0) == .idle && Thread.state(t) == .blocked)
                all.append(t)
            }
            return all
        }

        /// More waiters than a raise looks at under one hold of the lock: a bit goes to the oldest that wants it, wherever it is, and to one only; those
        /// taken out are passed over; a bit nobody wants stays.
        @Test func aRaiseReachesEveryWaiter() throws {
            let w = IpcTests.world(), s = Self.make(w), all = Self.sleepers(w, s, 300) { 1 << UInt64($0 / 50) }
            let rec = Arena.data(Kernel.arena(.signal), Self.object(w, s))
            func ready() -> [Int] { (0..<300).filter { Thread.state(all[$0]) == .ready } }
            #expect(IpcTests.server(w, .signalRaise, s, 1 << 40) == .resume && ready() == [] && Signals.bits(rec) == 1 << 40)
            #expect(IpcTests.server(w, .signalRaise, s, 1 << 5) == .resume && ready() == [250])
            #expect(Signals.cancel(rec, all[251]) && !Signals.cancel(rec, all[251]) && !Signals.cancel(rec, all[250]))
            #expect(IpcTests.server(w, .signalRaise, s, 0x3f) == .resume && ready() == [0, 50, 100, 150, 200, 250, 252])
            #expect(Signals.bits(rec) == 1 << 40 && Signals.waiters(rec) == 292)
        }
        static func object(_ w: IpcTests.World, _ s: UInt64) -> UInt64 {
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)) else { return ~0 }
            return e.index
        }

        /// Two cores raise at once, and one takes waiters out as the other's walk goes on: at the end no waiter sleeps whose bit is set, and each bit
        /// was given once or is still there. Then the signal ends under a raise: every waiter still there is woken with Revoked, once.
        @Test func raisesTimeoutsAndTheEndMeetOnTwoCores() throws {
            var lost = 0, twice = 0
            for round in 0..<25 {
                let w = IpcTests.world(), s = Self.make(w), index = Self.object(w, s), base = Kernel.arena(.signal), rec = Arena.data(base, index), generation = Arena.liveGeneration(base, index)!
                let all = Self.sleepers(w, s, 200) { 1 << UInt64(63 - $0 * 7 % 64) | 1 << UInt64($0 % 64) }
                Cores.touchFreeFrames()
                nonisolated(unsafe) var out: [Int] = []
                Cores.two { k in
                    for i in 0..<16 { Signals.raise(rec, 0xf << UInt64(k * 32 + i % 8 * 4)); if k == 1, unsafe Signals.cancel(rec, all[(i * 37 + round) % 200]) { unsafe out.append((i * 37 + round) % 200) } }
                }
                let bits = Signals.bits(rec), asleep = (0..<200).filter { Thread.state(all[$0]) == .blocked && !(unsafe out.contains($0)) }
                if asleep.contains(where: { Thread.waitMask(all[$0]) & bits != 0 }) || UInt64(asleep.count) != Signals.waiters(rec) { lost += 1 }
                Cores.two { k in
                    if k == 0 { for i in 0..<8 as Range<UInt64> { guard case .pinned = Arena.pin(base, index, generation: generation) else { continue }; Signals.raise(rec, 1 << (i * 5)); Arena.unpin(base, index) } }
                    else { _ = Arena.destroy(base, index, generation: generation) }
                }
                if asleep.contains(where: { Thread.state(all[$0]) != .ready }) { twice += 1 }
                for t in unsafe out { _ = Scheduler.wake(all[t]) }
                #expect((0..<Scheduler.coreCount).reduce(0) { $0 + Scheduler.queued($1) } == 200)
            }
            #expect(lost == 0 && twice == 0)
        }

        @Test func aDestroyedSignalFailsItsWaiters() throws {
            let w = IpcTests.world()
            let s = Self.make(w)
            #expect(IpcTests.client(w, .signalWait, s, 1, 0) == .idle)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)) else { Issue.record("no signal"); return }
            Arena.destroy(Kernel.arena(.signal), e.index, generation: e.objectGeneration)
            #expect(Thread.state(w.client) == .ready)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))
            #expect(IpcTests.client(w, .signalRaise, s, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))
            #expect(IpcTests.client(w, .signalWait, 0x99, 1, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.badHandle.rawValue))
        }
    }
}
