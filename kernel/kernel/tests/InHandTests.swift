// [BM] A blocked thread that a kernel step has in hand (a delivery, a reply, a fault's verdict) while another core kills it and its domain. Whoever
// took the thread out of what it waits on owes it the wake, so it stays counted in its domain and the domain is not reaped until the step is done: its
// record, table and address space are there for all of it. Once the kill woke the thread itself, another core discarded it, and the step went on in a
// record that was free. Then the same on two host threads: whatever the interleaving, every domain is reaped once, nothing stays in a table
// the reap has swept, and every frame comes back.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct InHandTests {
        typealias Dom = LastReferenceTests.Dom

        /// A server domain whose thread runs on core 0, with an endpoint, a signal to pass and a mapped page.
        struct Server { var dom: Dom, thread: UInt64, frame: UInt64, endpoint: UInt64, signal: UInt64, signalIndex: UInt64, page: UInt64 }
        static func server() throws -> Server {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let d = LastReferenceTests.domain(), t = SchedulerTests.thread(d.rec), f = FrameTable.alloc()!
            Domain.threadAdded(d.rec)
            #expect(Kernel.register(t))
            Scheduler.enqueue(t, on: 0)
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Scheduler.current(0) == t)
            let ep = LastReferenceTests.call(d, .endpointCreate).r1, s = LastReferenceTests.call(d, .signalCreate).r1
            return Server(dom: d, thread: t, frame: f, endpoint: ep, signal: s, signalIndex: try #require(LastReferenceTests.index(d, s, .signal)), page: page(d.rec))
        }
        static func page(_ rec: UInt64) -> UInt64 {
            let memory = Kernel.arena(.memory), m = MemoryObject.create(memory, pages: 1, eager: true)!, rw = Access(bits: 3)
            let (st, va) = Domain.map(rec, header: MemoryObject.header(Arena.data(memory, m.index)), objectPages: 1, offset: 0, pages: 1, hint: 0, access: rw, ceiling: rw, eager: true)
            #expect(st == .ok)
            MemoryObject.destroy(memory, m.index, generation: m.generation)                             // the mapping has it alone
            return va
        }
        /// A domain the server made, its one thread running on core 1, a copy of the endpoint in its table and a page mapped. Its slot is pinned: `rec` can be read after its reap.
        struct Child { var rec: UInt64, index: UInt64, handle: UInt64, thread: UInt64, endpoint: UInt64, page: UInt64 }
        static func child(of s: Server, frame: UInt64) throws -> Child {
            let h = LastReferenceTests.call(s.dom, .domainCreate).r1
            let i = try #require(LastReferenceTests.index(s.dom, h, .domain)), base = Kernel.arena(.domain), rec = Arena.data(base, i)
            #expect(Arena.pinPresent(base, i))
            let ep = LastReferenceTests.give(s.dom, s.endpoint, LastReferenceTests.all, to: Dom(rec: rec, table: Domain.capTable(rec)))
            let t = SchedulerTests.thread(rec), va = page(rec)
            SchedContext.release(Thread.sched(t))                                                      // its maker's reference: the thread has its own
            Domain.threadAdded(rec)
            #expect(Kernel.register(t))
            Scheduler.enqueue(t, on: 1)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: frame) == .resume && Scheduler.current(1) == t)
            Crucible.hostCore = 0
            return Child(rec: rec, index: i, handle: h, thread: t, endpoint: ep, page: va)
        }
        /// The child calls and the server receives it: the token, a reply owed.
        static func called(_ s: Server, _ c: Child) -> UInt64 {
            Crucible.hostCore = 1
            if case .blocked = Ipc.call(me: c.thread, core: 1, handle: c.endpoint, buffer: c.page, words: 2, tag: 7, replyWords: 4) {} else { Issue.record("the call did not wait") }
            Crucible.hostCore = 0
            guard case .result(.ok, let token, _, _, _) = Ipc.recv(me: s.thread, core: 0, handle: s.endpoint, buffer: s.page, capacity: 4) else { Issue.record("not received"); return 0 }
            return token
        }
        /// The child waits for a call.
        static func serve(_ c: Child) {
            Crucible.hostCore = 1
            if case .blocked = Ipc.recv(me: c.thread, core: 1, handle: c.endpoint, buffer: c.page, capacity: 4) {} else { Issue.record("not waiting") }
            Crucible.hostCore = 0
        }
        /// What another core does: ends the child's domain and discards what of it is on a queue. The state it leaves the domain in.
        static func end(_ c: Child, seen: UInt64) {
            Crucible.hostCore = 1
            Domain.kill(c.rec, code: 5)
            #expect(discard() == nil)
            Crucible.writeWord(seen, Domain.state(c.rec) + 1)
            Crucible.hostCore = 0
        }

        /// The other cores look at their queues until none has a killed thread left: what they found to run, if anything (the server's thread).
        static func discard() -> UInt64? {
            var found: UInt64? = nil
            for core in [1, 2, 3, 1, 2, 3] { Crucible.hostCore = core; if let t = Scheduler.pickNext(core) { found = t } }
            Crucible.hostCore = 0
            return found
        }

        @Test func aClientKilledDuringItsReplyKeepsItsDomainUntilTheReplyIsDone() throws {
            let s = try Self.server(), c = try Self.child(of: s, frame: FrameTable.alloc()!), token = Self.called(s, c)
            let seen = Cores.meet + 8; Crucible.writeWord(seen, 0)
            unsafe Crucible.duringResult = { Self.end(c, seen: seen) }
            #expect(Ipc.reply(me: s.thread, token: token, buffer: s.page, words: 2, tag: 0) == .ok)
            #expect(Crucible.readWord(seen) == 2 && Domain.state(c.rec) == 1)                          // dying, not reaped: the reply had its thread
            #expect(Self.discard() == nil && Domain.state(c.rec) == 3)                                 // discarded after its wake
        }

        @Test func aServerKilledDuringADeliveryKeepsItsDomainUntilTheDeliveryIsDone() throws {
            let s = try Self.server(), c = try Self.child(of: s, frame: FrameTable.alloc()!)
            Self.serve(c)
            let seen = Cores.meet + 8; Crucible.writeWord(seen, 0)
            unsafe Crucible.duringResult = { Self.end(c, seen: seen) }
            if case .blocked = Ipc.call(me: s.thread, core: 0, handle: s.endpoint, buffer: s.page, words: 2, tag: 7, replyWords: 4) {} else { Issue.record("not delivered") }
            #expect(Crucible.readWord(seen) == 2 && Domain.state(c.rec) == 1)
            // Discarded, reaped, and the token in its table closed: the caller is told, once.
            #expect(Self.discard() == s.thread && Domain.state(c.rec) == 3)
            #expect(Crucible.readWord(Thread.registers(s.thread)) == UInt64(Status.canceled.rawValue))
        }

        /// A reply refused (its buffer does not read) after the caller was killed: the token's call is over, and the caller was not left asleep.
        @Test func aRefusedReplyGivesTheCallBackOrEndsIt() throws {
            let s = try Self.server(), c = try Self.child(of: s, frame: FrameTable.alloc()!), token = Self.called(s, c)
            #expect(Ipc.reply(me: s.thread, token: token, buffer: 8, words: 2, tag: 0) == .invalid && Thread.callState(c.thread) == Thread.callTaken)
            #expect(Threads.claimCall(c.thread, serial: Thread.callSerial(c.thread)) == .mine)            // another thread of the server is answering it
            #expect(Ipc.reply(me: s.thread, token: token, buffer: s.page, words: 0, tag: 0) == .revoked)
            #expect(LastReferenceTests.index(s.dom, token, .replyToken) != nil)                        // it keeps the token: that answer may be refused
            Domain.kill(c.rec, code: 5)
            #expect(Thread.state(c.thread) == .blocked && Domain.state(c.rec) == 1)                     // in hand: the kill leaves it
            Threads.unclaimCall(c.thread)                                                              // the answer was refused
            #expect(Self.discard() == nil && Domain.state(c.rec) == 3)
            #expect(Ipc.reply(me: s.thread, token: token, buffer: s.page, words: 0, tag: 0) == .revoked)
        }

        /// A copy into a domain whose table its reap has shut is refused: a reference taken then would never be given back.
        @Test func nothingIsInstalledInAReapedDomainsTable() throws {
            let s = try Self.server(), c = try Self.child(of: s, frame: FrameTable.alloc()!)
            let held = Arena.handles(Kernel.arena(.signal), s.signalIndex)
            Self.end(c, seen: Cores.meet + 8)                                                          // its thread runs: it is dying
            Crucible.hostCore = 1
            Scheduler.leave(1, requeue: false, as: .exited, ticks: 0); Threads.ended(c.thread)
            Crucible.hostCore = 0
            #expect(Domain.state(c.rec) == 3)
            #expect(LastReferenceTests.call(s.dom, .capCopy, s.signal, UInt64(Rights.raise.bits), c.handle).status == .revoked)
            #expect(Arena.handles(Kernel.arena(.signal), s.signalIndex) == held)
        }

        /// A deadline comes due, and before the expiry ends the wait the thread is killed, discarded and its domain reaped: the record the expiry
        /// still reads stays until it is done.
        @Test func anExpiryKeepsTheThreadItTookUntilItIsDone() throws {
            let s = try Self.server(), c = try Self.child(of: s, frame: FrameTable.alloc()!)
            Crucible.clock = 10_000
            let sig = Arena.data(Kernel.arena(.signal), s.signalIndex)
            let g = try #require(Arena.liveGeneration(Kernel.arena(.signal), s.signalIndex))
            Crucible.hostCore = 1
            if case .blocked = Signals.wait(sig, index: s.signalIndex, generation: g, mask: 1, deadline: 12_000, me: c.thread, core: 1) {} else { Issue.record("not asleep") }
            let d = try #require(Deadlines.due(1, now: 12_000))
            Signals.raise(sig, 1)                                                                      // another core wins the wait
            Domain.kill(c.rec, code: 5)
            #expect(Self.discard() == nil && Domain.state(c.rec) == 3)
            #expect(d.thread == c.thread && FrameTable.state(of: c.thread) == .allocated)
            Deadlines.end(d)
            #expect(FrameTable.state(of: c.thread) == .free)
        }

        /// One core answers the child's call, or calls the child, passing a signal; the other ends its domain and discards its thread.
        @Test(arguments: [true, false]) func anEndAndAMessageMeetOnTwoCores(replying: Bool) throws {
            var s = try Self.server()
            let f = FrameTable.alloc()!, signals = Kernel.arena(.signal), base = Kernel.arena(.domain)
            Cores.touchFreeFrames()
            let held = Arena.handles(signals, s.signalIndex), served = Cores.meet + 8, missed = Cores.meet + 16
            Crucible.writeWord(served, 0); Crucible.writeWord(missed, 0)
            var free: UInt64 = 0, turn = 0
            while turn < 300 || (turn < 1_000 && (Cores.read(served) < 5 || Cores.read(missed) < 5)) {
                Crucible.hostCore = 0
                let c = try Self.child(of: s, frame: f)
                let token = replying ? Self.called(s, c) : 0
                if !replying { Self.serve(c) }
                #expect(UserMemory.write(s.dom.rec, s.page, words: 1, from: Self.word(s.signal, f)))
                let server = s
                Cores.two { k in
                    if k == 1 {
                        var d = turn % 64; while d > 0 { d -= 1; Crucible.relax() }; 
                        Domain.kill(c.rec, code: 5)
                        for core in 1...3 { if let t = Scheduler.pickNext(core) { precondition(t == server.thread); Self.toCoreZero(t, from: core) } }      // discards what the kill woke
                        return
                    }
                    if replying { Cores.count(Ipc.reply(me: server.thread, token: token, buffer: server.page, words: 1 | 1 << 8, tag: 0) == .ok ? served : missed); return }
                    if case .blocked = Ipc.call(me: server.thread, core: 0, handle: server.endpoint, buffer: server.page, words: 1 | 1 << 8, tag: 0, replyWords: 0, deadline: 1) { Cores.count(served) }
                    else { Cores.count(missed) }
                }
                for core in [1, 2, 3, 1] { Crucible.hostCore = core; if let t = Scheduler.pickNext(core) { #expect(t == server.thread); Self.toCoreZero(t, from: core) } }
                Crucible.hostCore = 0
                if Scheduler.current(0) == 0 { #expect(Scheduler.pickNext(0) == s.thread) }
                #expect(Domain.state(c.rec) == 3 && Arena.handles(signals, s.signalIndex) == held)
                #expect(CapTable.close(s.dom.table, Handle(raw: c.handle)) == .ok)
                Arena.unpin(base, c.index)
                if turn == 0 { free = FrameTable.freeFrames } else { #expect(FrameTable.freeFrames == free) }
                s.thread = Scheduler.current(0); turn += 1
            }
            #expect(Crucible.rootsFreedInUse == 0)
        }
        /// The core gives the server's thread up to core 0. (Requeued on a core that never picks again it would wait for ever: a thief leaves a core its only thread.)
        static func toCoreZero(_ t: UInt64, from core: Int) { Scheduler.leave(core, requeue: false, ticks: 0); if Thread.claim(t) { Scheduler.enqueue(t, on: 0) } }
        static func word(_ v: UInt64, _ at: UInt64) -> UInt64 { Crucible.writeWord(at, v); return at }
    }
}
