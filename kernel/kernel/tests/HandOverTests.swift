// [BM] A call's hand-over: on a machine with no idle core, a caller's server runs next on the caller's core for what is left of the caller's slice, and the
// answer gives the core back so; whoever computes there waits no longer than for the caller alone.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct HandOverTests {
        /// One core and its frame: `server` waits for a call on `endpoint`, `client` runs, 1000 ns into its slice, and `busy` is queued behind it.
        struct World { var dom: UInt64, f: UInt64, server: UInt64, client: UInt64, busy: UInt64, base: UInt64, badge: UInt64, end: UInt64 }

        static func thread(_ d: UInt64, _ arg: UInt64, kind: SchedKind = .timeshare, priority: UInt64 = 5, budget: UInt64 = 0) -> UInt64 {
            let s = SchedContext.create(kind: kind, priority: priority, quantum: 2, budget: budget, period: budget == 0 ? 0 : 1000)!
            let t = Thread.create(domain: d, sched: s, entry: 0x10000 + arg, sp: 0x20000, arg: arg, core: 0)!
            #expect(Kernel.register(t))
            Scheduler.enqueue(t, on: 0)
            return t
        }
        static func call(_ w: World, _ n: Call, _ a: UInt64...) -> Resume { trap(w.f, n, a) }
        static func trap(_ f: UInt64, _ n: Call, _ a: [UInt64]) -> Resume {
            for i in 0..<6 { Crucible.writeWord(f + UInt64(i) * 8, i < a.count ? a[i] : 0) }
            Crucible.writeWord(f + 8 * 8, UInt64(n.rawValue))
            return Kernel.enter(core: 0, cause: .call, frame: f)
        }

        static func world(inSet: Bool, kind: SchedKind = .timeshare, serverPriority: UInt64 = 5, serverBudget: UInt64 = 0) -> World {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            Crucible.slowCores = []; Crucible.hostCore = 0; Crucible.clock = 1_000
            #expect(Scheduler.boot(cores: 1)); #expect(Kernel.boot())
            let d = Domain.create()!, f = FrameTable.alloc()!
            let m = MemoryObject.create(Kernel.arena(.memory), pages: 1, eager: false)!
            let (st, va) = Domain.map(d, header: MemoryObject.header(Arena.data(Kernel.arena(.memory), m.index)), objectPages: 1, offset: 0, pages: 1, hint: 0,
                                      access: Access(bits: 3), ceiling: Access(bits: 3), eager: false)
            #expect(st == .ok)
            let server = thread(d, 1, kind: kind, priority: serverPriority, budget: serverBudget)
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Scheduler.current(0) == server)
            #expect(trap(f, .endpointCreate, []) == .resume)
            let ep = Crucible.readWord(f + 8)
            #expect(trap(f, .badgeMint, [ep, 0xb0b]) == .resume)
            let badge = Crucible.readWord(f + 8)
            let client = thread(d, 2)
            if inSet {                                                                       // as every service waits: on a set its endpoint is in
                #expect(trap(f, .waitsetCreate, []) == .resume)
                let set = Crucible.readWord(f + 8)
                #expect(trap(f, .waitsetWatch, [set, ep, 1, 0xc00]) == .resume && Crucible.readWord(f) == 0)
                #expect(trap(f, .waitsetWait, [set, va + 0x800, 8]) == .resume)
            } else {
                #expect(trap(f, .ipcRecv, [ep, va + 0x400, 8]) == .resume)
            }
            #expect(Thread.state(server) == .blocked && Scheduler.current(0) == client && Scheduler.handovers(0) == 0)
            let busy = thread(d, 3)
            let end = Deadlines.sliceEnd(0)
            Crucible.clock += 1_000
            return World(dom: d, f: f, server: server, client: client, busy: busy, base: va, badge: badge, end: end)
        }
        /// The count that a wake reads is the cores' own marks added up, as they go idle and find work.
        @Test func theIdleCoresAreCounted() throws {
            func marked() -> UInt64 { (0..<Scheduler.coreCount).reduce(0) { $0 + (Scheduler.isIdle($1) ? 1 : 0) } }
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            Crucible.slowCores = []; Crucible.hostCore = 0; Crucible.clock = 1_000
            #expect(Scheduler.boot(cores: 3)); #expect(Kernel.boot())
            #expect(Scheduler.idleCores == 3 && marked() == 3)
            let d = Domain.create()!, f = FrameTable.alloc()!
            _ = Self.thread(d, 1); _ = Self.thread(d, 2)
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Scheduler.idleCores == 2 && marked() == 2)
            Crucible.hostCore = 1
            #expect(Scheduler.pickNext(1) != nil && Scheduler.idleCores == 1 && marked() == 1)            // it stole the second
            Crucible.hostCore = 2
            for _ in 0..<3 { #expect(Scheduler.pickNext(2) == nil && Scheduler.idleCores == 1) }          // nothing to run: counted once however often it looks
            Crucible.hostCore = 1
            Scheduler.leave(1, requeue: false, ticks: 0)
            #expect(Scheduler.pickNext(1) == nil && Scheduler.idleCores == 2 && marked() == 2)
            Crucible.hostCore = 0
        }

        static func ask(_ w: World) -> Resume { call(w, .ipcCall, w.badge, w.base, 1, 7, 4) }

        @Test(arguments: [false, true]) func theServerRunsNextInTheCallersSlice(inSet: Bool) throws {
            let w = Self.world(inSet: inSet)
            #expect(Self.ask(w) == .resume)
            #expect(Scheduler.current(0) == w.server && Thread.state(w.busy) == .ready && Scheduler.handovers(0) == 1)
            #expect(Deadlines.sliceEnd(0) == w.end)                                          // no slice of its own
        }

        @Test func theAnswerGivesTheCoreBackInTheSameSlice() throws {
            let w = Self.world(inSet: false)
            #expect(Self.ask(w) == .resume && Scheduler.current(0) == w.server)
            let token = Crucible.readWord(w.f + 8)
            #expect(Self.call(w, .ipcReply, token, w.base + 0x100, 1, 9) == .resume)
            #expect(Scheduler.current(0) == w.server && Scheduler.handovers(0) == 2)         // the server goes on until it waits
            #expect(Self.call(w, .signalCreate) == .resume)
            let s = Crucible.readWord(w.f + 8)
            #expect(Self.call(w, .signalWait, s, 1, 0) == .resume)
            #expect(Scheduler.current(0) == w.client && Crucible.readWord(w.f) == 0 && Crucible.readWord(w.f + 8) == 9)
            #expect(Deadlines.sliceEnd(0) == w.end)
            Crucible.clock = w.end                                                            // the one slice is over: the other's turn, with a whole one
            #expect(Kernel.enter(core: 0, cause: .tick, frame: w.f) == .resume && Scheduler.current(0) == w.busy)
            #expect(Deadlines.sliceEnd(0) == w.end + 2 * Deadlines.sliceNanoseconds)
        }

        /// Two threads that call each other for ever have one slice between them, and then wait their turn.
        @Test func callsForEverTakeOneSlice() throws {
            let w = Self.world(inSet: false)
            #expect(Self.ask(w) == .resume && Scheduler.current(0) == w.server)
            let token = Crucible.readWord(w.f + 8)
            #expect(Self.call(w, .ipcReply, token, w.base + 0x100, 1, 9) == .resume)
            Crucible.clock = w.end                                                            // the slice ends with the client in front
            #expect(Kernel.enter(core: 0, cause: .tick, frame: w.f) == .resume && Scheduler.current(0) == w.busy)
            #expect(Scheduler.queued(0) == 2 && Thread.state(w.client) == .ready && Thread.state(w.server) == .ready)
            Crucible.clock = Deadlines.sliceEnd(0)
            #expect(Kernel.enter(core: 0, cause: .tick, frame: w.f) == .resume)
            #expect(Scheduler.current(0) == w.server || Scheduler.current(0) == w.client)
            #expect(Deadlines.sliceEnd(0) == Crucible.clock + 2 * Deadlines.sliceNanoseconds)
        }

        /// The notice that a badge's last handle closed wakes the server too: it is in front, and runs when the closer calls next, or waits.
        @Test(arguments: [false, true]) func aNoticePutsTheServerInFrontForTheNextCall(inSet: Bool) throws {
            let w = Self.world(inSet: inSet)
            let table = Domain.capTable(w.dom)
            guard case .entry(let e) = CapTable.find(table, Handle(raw: w.badge), kind: .badge, need: Ipc.callRight) else { Issue.record("no badge"); return }
            #expect(Ipc.badgeRef(index: e.index, generation: e.objectGeneration, value: 0xc1, made: true))
            #expect(Ipc.badgeRef(index: e.index, generation: e.objectGeneration, value: 0xc1, made: false))
            #expect(Scheduler.current(0) == w.client && Thread.state(w.server) == .ready && Scheduler.handovers(0) == 1)     // the closer goes on
            #expect(Self.ask(w) == .resume && Scheduler.current(0) == w.server && Thread.state(w.busy) == .ready)
            #expect(Deadlines.sliceEnd(0) == w.end)
        }

        /// The slice is one, the time is each thread's own: the caller's until it calls, the server's from then on.
        @Test func eachIsChargedForItsPartOfTheSlice() throws {
            let w = Self.world(inSet: false)
            let caller = TimeWords.ran(w.client) &+ Crucible.clock, server = TimeWords.ran(w.server)
            Crucible.clock += 300
            #expect(Self.ask(w) == .resume && Scheduler.current(0) == w.server && Deadlines.sliceEnd(0) == w.end)
            Crucible.clock += 200
            #expect(TimeWords.ran(w.client) == caller + 300 && TimeWords.ran(w.server) &+ Crucible.clock == server + 200)
        }

        @Test func aSliceThatIsOverIsNotHandedOn() throws {
            let w = Self.world(inSet: false)
            Crucible.clock = w.end
            #expect(Self.ask(w) == .resume)
            #expect(Scheduler.current(0) == w.busy && Scheduler.handovers(0) == 0)
        }

        @Test func onlyOrdinaryEqualsWithoutABudgetHandOver() throws {
            for (kind, priority, budget) in [(SchedKind.fixed, UInt64(5), UInt64(0)), (.timeshare, 4, 0), (.timeshare, 5, 100)] {
                let w = Self.world(inSet: false, kind: kind, serverPriority: priority, serverBudget: budget)
                #expect(Self.ask(w) == .resume)
                #expect(Scheduler.handovers(0) == 0 && Scheduler.current(0) == w.busy && Thread.state(w.server) == .ready)
            }
        }

        /// One thread at most is in front; the next one woken so queues like any other.
        @Test func oneAtMostIsInFront() throws {
            let w = Self.world(inSet: false)
            #expect(Self.ask(w) == .resume && Scheduler.current(0) == w.server)
            let token = Crucible.readWord(w.f + 8)
            #expect(Self.call(w, .ipcReply, token, w.base + 0x100, 1, 9) == .resume && Scheduler.handovers(0) == 2)
            let s = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0)!
            let third = Thread.create(domain: w.dom, sched: s, entry: 0x10000, sp: 0x20000, arg: 4, core: 0)!
            Thread.setState(third, .blocked)
            #expect(Scheduler.wake(third, handOver: .turn) && Thread.state(third) == .ready && Scheduler.handovers(0) == 2)
            Scheduler.leave(0, requeue: false, ticks: 0)
            #expect(Scheduler.pickNext(0) == w.client)
        }

        /// A new thread of the world's domain that waits.
        static func waiting(_ w: World) -> UInt64 {
            let s = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0)!
            let t = Thread.create(domain: w.dom, sched: s, entry: 0x10000, sp: 0x20000, arg: 4, core: 0)!
            Thread.setState(t, .blocked)
            return t
        }

        /// Who waits for an answer comes before who was told in passing: that one goes to the back. Not the other way round.
        @Test func anAnswerTakesTheFrontFromANotice() throws {
            let w = Self.world(inSet: false)
            let told = Self.waiting(w), other = Self.waiting(w), called = Self.waiting(w), late = Self.waiting(w)
            #expect(Scheduler.wake(told, handOver: .notice) && Scheduler.handovers(0) == 1)
            #expect(Scheduler.wake(other, handOver: .notice) && Scheduler.handovers(0) == 1)
            #expect(Scheduler.wake(called, handOver: .turn) && Scheduler.handovers(0) == 2)
            #expect(Scheduler.wake(late, handOver: .notice) && Scheduler.handovers(0) == 2)
            var order: [UInt64] = []
            Scheduler.leave(0, requeue: false, ticks: 0)
            while let t = Scheduler.pickNext(0) { order.append(t); Scheduler.leave(0, requeue: false, ticks: 0) }
            #expect(order == [called, w.busy, other, told, late])
        }

        /// A Signal raised by a program: who waits on it is in front for when the raiser waits; one raised by the machine hands nothing over.
        @Test(arguments: [false, true]) func aRaiseByAProgramIsANotice(program: Bool) throws {
            let w = Self.world(inSet: false)
            #expect(Self.call(w, .signalCreate) == .resume)
            let s = Crucible.readWord(w.f + 8)
            #expect(Self.call(w, .signalWait, s, 1, 0) == .resume && Scheduler.current(0) == w.busy)
            let clock = Crucible.clock
            #expect(clock < Deadlines.sliceEnd(0))
            if program { #expect(Self.call(w, .signalRaise, s, 1) == .resume) }
            else {
                guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)) else { Issue.record("no signal"); return }
                Signals.raise(Arena.data(Kernel.arena(.signal), e.index), 1)
            }
            #expect(Scheduler.current(0) == w.busy && Thread.state(w.client) == .ready && Scheduler.handovers(0) == (program ? 1 : 0))
        }

        @Test func anIdleCoreTakesTheServerAsBefore() throws {
            let w = IpcTests.world()                                                          // four cores: two of them idle
            #expect(IpcTests.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == .idle)
            #expect(IpcTests.client(w, .ipcCall, w.badge, w.base, 1, 7, 4) == .idle)
            #expect(Scheduler.handovers(1) == 0 && Scheduler.handovers(0) == 0 && Thread.lastCore(w.server) == 0)
        }
    }
}
