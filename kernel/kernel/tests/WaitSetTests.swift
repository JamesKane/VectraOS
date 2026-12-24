// [BM] Wait_Set on the host: sources are a Signal and an Endpoint; the waiter is the client thread on core 1, management on core 0.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct WaitSetTests {
        static func create(_ w: IpcTests.World) -> UInt64 { _ = IpcTests.server(w, .waitsetCreate, 0); return Crucible.readWord(w.fs + 8) }
        static func watch(_ w: IpcTests.World, _ set: UInt64, _ src: UInt64, _ mask: UInt64, _ cookie: UInt64) -> UInt64 {
            _ = IpcTests.server(w, .waitsetWatch, set, src, mask, cookie); return Crucible.readWord(w.fs)
        }
        static func wait(_ w: IpcTests.World, _ set: UInt64, _ deadline: UInt64 = 0) -> Resume { IpcTests.client(w, .waitsetWait, set, w.base + 0x800, 8, deadline) }
        static func events(_ w: IpcTests.World, _ n: Int) -> [[UInt64]] {
            let all = IpcTests.get(w, w.base + 0x800, n * 4)
            return (0..<n).map { Array(all[$0 * 4..<$0 * 4 + 4]) }
        }
        static func signal(_ w: IpcTests.World) -> UInt64 { _ = IpcTests.server(w, .signalCreate); return Crucible.readWord(w.fs + 8) }
        /// The waiter resumes and issues its call again (it was woken to drain).
        static func resume(_ w: IpcTests.World, _ set: UInt64, _ deadline: UInt64 = 0) -> Resume {
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume)
            return Kernel.enter(core: 1, cause: .call, frame: w.fc)
        }

        @Test func aWatchShowsWhatIsAlreadySetAndAWaitTakesIt() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            _ = IpcTests.server(w, .signalRaise, s, 0b101)
            #expect(Self.watch(w, set, s, 0b100, 77) == 0)
            #expect(Self.wait(w, set) == .resume && Crucible.readWord(w.fc) == 0 && Crucible.readWord(w.fc + 8) == 1)
            let e = Self.events(w, 1)[0]
            #expect(e[0] == 77 && e[1] == 0b100 && e[2] == UInt64(Kind.signal.rawValue) && e[3] == 0)
            #expect(Self.wait(w, set, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))        // taken: nothing again
        }

        @Test func raisesCoalesceAndTheWaiterIsWokenByRestartingItsCall() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            #expect(Self.watch(w, set, s, 0xff, 5) == 0)
            #expect(Self.wait(w, set) == .idle && Thread.state(w.client) == .blocked)
            let pcBefore = Crucible.readWord(Thread.registers(w.client) + 32 * 8)
            Crucible.kicks = []
            _ = IpcTests.server(w, .signalRaise, s, 0x01)
            #expect(Thread.state(w.client) == .ready && Crucible.kicks == [1])
            _ = IpcTests.server(w, .signalRaise, s, 0x10)                                                // a second raise: still one registration
            #expect(Crucible.readWord(Thread.registers(w.client) + 32 * 8) == pcBefore &- 4)           // the call will be issued again
            #expect(Self.resume(w, set) == .resume && Crucible.readWord(w.fc + 8) == 1)
            #expect(Self.events(w, 1)[0][1] == 0x11)
        }

        /// Two raises on one core while the other drains the set or goes to sleep on it: every bit comes, in one drain or another, and a waiter that
        /// slept is awake.
        @Test func aRaiseMeetsADrainOnTwoCores() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            #expect(Self.watch(w, set, s, 0xff, 5) == 0)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)),
                  case .entry(let se) = CapTable.find(Domain.capTable(w.dom), Handle(raw: set), kind: .waitSet, need: Rights(bits: 0)) else { Issue.record("handles"); return }
            let signal = Arena.data(Kernel.arena(.signal), e.index), setRec = Arena.data(Kernel.arena(.waitSet), se.index)
            Cores.touchFreeFrames()
            let slept = Cores.meet + 64, spin = Cores.meet + 72
            var rounds = 0, bad = 0, core = 1, sleeps = 0
            func drain(_ deadline: UInt64) -> (blocked: Bool, bits: UInt64) {
                guard case .result(let st, let n, _, _, _) = WaitSets.wait(set: setRec, buffer: w.base + 0x800, capacity: 8, deadline: deadline, me: w.client, core: core) else { return (true, 0) }
                return (false, st == .ok && n == 1 ? Self.events(w, 1)[0][1] : 0)
            }
            while rounds < 400, bad == 0 {
                nonisolated(unsafe) var first = (blocked: false, bits: UInt64(0))
                Cores.two { k in
                    if k == 1 { unsafe first = drain(0); return }
                    var n = 0
                    while n < rounds % 50 * 4 { Cores.count(spin); n += 1 }                       // a different head start each round, so both orders come
                    Signals.raise(signal, 1); Signals.raise(signal, 2)
                }
                var got = unsafe first.bits
                if unsafe first.blocked {
                    sleeps += 1; Cores.count(slept)
                    core = Int(Thread.lastCore(w.client))
                    if Thread.state(w.client) != .ready || Scheduler.pickNext(core) != w.client { bad += 1; break }
                }
                got |= drain(1).bits
                if got != 3 || drain(1).bits != 0 { bad += 1 }
                _ = Signals.wait(signal, index: e.index, generation: e.objectGeneration, mask: 3, deadline: 1, me: w.client, core: core)    // the signal's own bits, for the next round
                rounds += 1
            }
            #expect(bad == 0 && rounds == 400)
            _ = sleeps
        }

        /// A source that ends on one core as the other takes its last event: the event comes, then the end, once, and the registration is free after it
        /// (one freed while its end was still queued would be in both of the set's lists).
        @Test func aSourceEndsWhileItsEventIsTaken() throws {
            let w = IpcTests.world()
            let set = Self.create(w)
            guard case .entry(let se) = CapTable.find(Domain.capTable(w.dom), Handle(raw: set), kind: .waitSet, need: Rights(bits: 0)) else { Issue.record("handle"); return }
            let setRec = Arena.data(Kernel.arena(.waitSet), se.index), spin = Cores.meet + 72
            var rounds = 0, bad = 0
            func drain() -> [UInt64] {                                                              // each event: its bits, and 1 << 32 for an end
                guard case .result(let st, let n, _, _, _) = WaitSets.wait(set: setRec, buffer: w.base + 0x800, capacity: 8, deadline: 1, me: w.client, core: 1), st == .ok else { return [] }
                return Self.events(w, Int(n)).map { $0[1] | ($0[2] >> 32) << 32 }
            }
            while rounds < 1000, bad == 0 {
                let s = Self.signal(w)
                #expect(Self.watch(w, set, s, 1, 5) == 0)
                guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)) else { bad += 1; break }
                Signals.raise(Arena.data(Kernel.arena(.signal), e.index), 1)
                Cores.touchFreeFrames()
                nonisolated(unsafe) var first: [UInt64] = []
                Cores.two { k in
                    if k == 1 { unsafe first = drain(); return }
                    var n = 0
                    while n < rounds % 40 { Cores.count(spin); n += 1 }
                    Arena.destroy(Kernel.arena(.signal), e.index, generation: e.objectGeneration)
                }
                let all = unsafe first + drain() + drain()
                if all != [1, 1 << 32], all != [1 | 1 << 32] { Issue.record("round \(rounds): \(all)"); bad += 1 }
                if WaitSets.registrations(setRec) != 0 { bad += 1 }
                _ = CapTable.close(Domain.capTable(w.dom), Handle(raw: s))
                rounds += 1
            }
            #expect(bad == 0 && rounds == 1000)
        }

        @Test func anEndpointIsReadableWhenACallIsQueued() throws {
            let w = IpcTests.world()
            let set = Self.create(w)
            #expect(Self.watch(w, set, w.endpoint, 1, 9) == 0)
            #expect(Self.watch(w, set, w.endpoint, 2, 9) == UInt64(Status.invalid.rawValue))             // one bit only
            IpcTests.put(w, w.base, [1])
            #expect(Self.wait(w, set, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))
            #expect(IpcTests.client(w, .ipcCall, w.badge, w.base, 1, 5, 1) == .idle)
            #expect(IpcTests.server(w, .waitsetWait, set, w.base + 0x800, 8, 1) == .resume && Crucible.readWord(w.fs + 8) == 1)    // the server thread drains it
            #expect(Self.events(w, 1)[0][0] == 9 && Self.events(w, 1)[0][1] == 1)
        }

        @Test func aDestroyedSourcePostsOneDeadEventAndTheRegistrationIsFreed() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            #expect(Self.watch(w, set, s, 1, 3) == 0)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)),
                  case .entry(let se) = CapTable.find(Domain.capTable(w.dom), Handle(raw: set), kind: .waitSet, need: Rights(bits: 0)) else { Issue.record("handles"); return }
            let setRec = Arena.data(Kernel.arena(.waitSet), se.index)
            #expect(WaitSets.registrations(setRec) == 1)
            Arena.destroy(Kernel.arena(.signal), e.index, generation: e.objectGeneration)
            #expect(Self.wait(w, set, 1) == .resume && Crucible.readWord(w.fc + 8) == 1)
            let ev = Self.events(w, 1)[0]
            #expect(ev[0] == 3 && ev[2] == UInt64(Kind.signal.rawValue) | 1 << 32)
            #expect(WaitSets.registrations(setRec) == 0)                                                  // delivered: freed
            #expect(Self.wait(w, set, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))
        }

        @Test func unwatchLimitsAndRewatch() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            #expect(Self.watch(w, set, s, 1, 1) == 0)
            #expect(Self.watch(w, set, s, 3, 2) == 0)                                                     // replaces mask and cookie
            _ = IpcTests.server(w, .signalRaise, s, 2)
            #expect(Self.wait(w, set, 1) == .resume && Self.events(w, 1)[0][0] == 2)
            #expect(Self.watch(w, set, s, 0, 0) == 0)                                                     // unwatch
            _ = IpcTests.server(w, .signalRaise, s, 2)
            #expect(Self.wait(w, set, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))
            var last: UInt64 = 0
            for _ in 0..<9 { let o = Self.create(w); last = Self.watch(w, o, s, 1, 0) }
            #expect(last == UInt64(Status.limit.rawValue))                                                // the 9th watcher of one source
        }

        @Test func aDestroyedSetFailsItsWaiterAndLetsGoOfItsSources() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            #expect(Self.watch(w, set, s, 1, 1) == 0)
            #expect(Self.wait(w, set) == .idle)
            guard case .entry(let se) = CapTable.find(Domain.capTable(w.dom), Handle(raw: set), kind: .waitSet, need: Rights(bits: 0)) else { Issue.record("set"); return }
            Arena.destroy(Kernel.arena(.waitSet), se.index, generation: se.objectGeneration)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))
            let set2 = Self.create(w)
            #expect(Self.watch(w, set2, s, 1, 1) == 0)                                                    // the signal's entry was released
            _ = IpcTests.server(w, .signalRaise, s, 1)                                                    // and a raise posts nowhere stale
        }

        @Test func aDeadlineAndASecondWaiter() throws {
            let w = IpcTests.world()
            let set = Self.create(w), s = Self.signal(w)
            #expect(Self.watch(w, set, s, 1, 1) == 0)
            Crucible.clock = 10_000
            #expect(Self.wait(w, set, 12_000) == .idle)
            Crucible.clock = 12_000; Kernel.expire(1)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.timedOut.rawValue))
            _ = IpcTests.server(w, .signalRaise, s, 1)                                                    // nobody waits: the event stays
            #expect(Self.wait(w, set, 1) == .resume && Crucible.readWord(w.fc + 8) == 1)
        }

        /// A domain's death is posted to a set a thread sleeps on; as that thread is woken, the set's last handle closes on another core, so the
        /// post's own pin is the set's last. The set's end takes the lock of each source it watches: the dying domain's is one.
        @Test func aSetThatEndsWhileItsSourcePostsToItEndsAfterThePost() throws {
            let w = IpcTests.world()
            let set = Self.create(w)
            #expect(KillTests.s(w, .domainCreate) == 0); let hc = KillTests.r1(w)
            #expect(Self.watch(w, set, hc, 1, 9) == 0)
            #expect(Self.wait(w, set) == .idle && Thread.state(w.client) == .blocked)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: set), kind: .waitSet, need: Rights(bits: 0)) else { throw ReapTests.Missing() }
            var ended = false
            Crucible.duringKick = { ended = Arena.destroy(Kernel.arena(.waitSet), e.index, generation: e.objectGeneration) }
            Crucible.relaxLimit = 1_000_000
            defer { Crucible.relaxLimit = 0; Crucible.duringKick = nil }
            #expect(KillTests.s(w, .domainKill, hc, 3) == 0)
            #expect(ended && Arena.isFree(Kernel.arena(.waitSet), e.index))
        }

        /// The same, the set already ending as the post comes: the post's pin is refused, but it is counted a moment, and the pin that held the set
        /// goes in that moment. Giving the refused pin back is then the set's end, which again must wait for the source's lock.
        @Test func aSetThatIsEndingAsItsSourcePostsToItEndsAfterThePost() throws {
            let w = IpcTests.world()
            let set = Self.create(w), sets = Kernel.arena(.waitSet)
            #expect(KillTests.s(w, .domainCreate) == 0); let hc = KillTests.r1(w)
            #expect(Self.watch(w, set, hc, 1, 9) == 0)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: set), kind: .waitSet, need: Rights(bits: 0)),
                  case .entry(let c) = CapTable.find(Domain.capTable(w.dom), Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { throw ReapTests.Missing() }
            let rec = Arena.data(Kernel.arena(.domain), c.index)
            #expect(Arena.pin(sets, e.index, generation: e.objectGeneration) == .pinned)       // another core is in a call on the set
            #expect(Arena.destroy(sets, e.index, generation: e.objectGeneration))
            Crucible.relaxLimit = 1_000_000
            defer { Crucible.relaxLimit = 0 }
            Domain.lockWatchers(rec)
            let told = WaitSets.post(rec, from: 496, bits: 1)
            Arena.unpin(sets, e.index)                                                         // the call ends: not the last, the post's is counted
            #expect(!Arena.isFree(sets, e.index))
            Domain.unlockWatchers(rec)
            WaitSets.told(told)
            #expect(Arena.isFree(sets, e.index))
        }
    }
}
