// [BM] A domain and a thread outlive their arena slots' end when the domain that made them ends first: the thread runs on, or waits in some
// object's queue, or is killed and not yet discarded. Until they are done their records stay, and the walks that must reach every living one
// (a kill's, a window's or a shrunk Memory's severing) still do.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct HoldTests {
        static func index(_ d: LastReferenceTests.Dom, _ h: UInt64, _ kind: Kind) throws -> CapTable.Entry {
            guard case .entry(let e) = CapTable.find(d.table, Handle(raw: h), kind: kind, need: Rights(bits: 0)) else { throw ReapTests.Missing() }
            return e
        }

        /// The maker ends while its child's thread is queued: the child's slot is destroyed, its thread not yet discarded, its pages mapped.
        @Test func aShrinkReachesADomainWhoseSlotIsDestroyedAndWhoseThreadHasNotEnded() throws {
            _ = KernelTests.boot()
            let maker = LastReferenceTests.domain(), domains = Kernel.arena(.domain)
            let c = try ReapTests.child(of: maker)
            let made = try #require(MemoryObject.create(Kernel.arena(.memory), pages: 2, eager: false))
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), made.index))
            let (st, va) = Domain.map(c.rec, header: h, objectPages: 2, offset: 0, pages: 2, hint: 0, access: .read, ceiling: .read, eager: false)
            #expect(st == .ok && Domain.fault(c.rec, va, want: .read) && Domain.fault(c.rec, va + 4096, want: .read))
            Domain.kill(maker.rec, code: 1)
            #expect(Domain.state(c.rec) == 1 && Arena.liveGeneration(domains, c.index) == nil && !Arena.isFree(domains, c.index))
            #expect(Crucible.translate(Domain.root(c.rec), va + 4096) != nil)
            Domain.sever(header: h, from: 1)
            #expect(Crucible.translate(Domain.root(c.rec), va) != nil && Crucible.translate(Domain.root(c.rec), va + 4096) == nil)
            #expect(Scheduler.pickNext(0) == nil && Arena.isFree(domains, c.index))
            #expect(!Arena.pinPresent(domains, c.index))
        }

        /// A thread one domain made in another it does not own: its maker's end destroys the slot, and the thread, asleep on a Signal, goes on.
        /// Its record stays, it wakes and runs, a kill of its own domain finds it, and the frame goes with it.
        @Test func aThreadOutlivesTheDomainThatMadeItAndIsStillKilledWithItsOwn() throws {
            _ = KernelTests.boot()
            let maker = LastReferenceTests.domain(), home = LastReferenceTests.domain(), threads = Kernel.arena(.thread)
            let sched = LastReferenceTests.call(maker, .schedCreate, 0, 5, 4).r1
            let ctx = Arena.data(Kernel.arena(.schedContext), try Self.index(maker, sched, .schedContext).index)
            let t = try #require(Thread.create(domain: home.rec, sched: ctx, entry: 0x10000, sp: 0, arg: 0, core: 0))
            let made = Syscall.admit(maker.table, { Kernel.arena($0) }, t, into: home.rec)
            #expect(made.status == .ok)
            let slot = try Self.index(maker, made.r1, .thread).index
            Scheduler.enqueue(t, on: 0)
            #expect(Scheduler.pickNext(0) == t)
            let s = Signals.create()!
            #expect({ if case .blocked = Signals.wait(s, index: 0, generation: 0, mask: 1, deadline: 0, me: t, core: 0) { true } else { false } }())
            Domain.kill(maker.rec, code: 1)
            #expect(Domain.state(maker.rec) == 3 && Arena.liveGeneration(threads, slot) == nil)
            #expect(FrameTable.state(of: t) == .allocated && FrameTable.state(of: ctx) == .allocated)
            Signals.raise(s, 1)
            let core = Thread.lastCore(t)                                                   // an idle one took it
            Crucible.hostCore = core
            defer { Crucible.hostCore = 0 }
            #expect(Thread.state(t) == .ready && Scheduler.pickNext(core) == t)
            Domain.kill(home.rec, code: 2)
            #expect(Thread.killed(t) && Domain.state(home.rec) == 1)                        // found, though its slot is destroyed
            let f = FrameTable.alloc()!
            #expect(Kernel.enter(core: core, cause: .kick, frame: f) == .idle)
            #expect(Domain.state(home.rec) == 3 && Arena.isFree(threads, slot))
            #expect(FrameTable.state(of: t) == .free && FrameTable.state(of: ctx) == .free)
        }

        /// A killed thread still queued as its maker's sweep passes gives its frame back once a core has discarded it.
        @Test func aThreadSweptWhileItIsQueuedLeaksNoFrame() throws {
            _ = KernelTests.boot()
            let warm = LastReferenceTests.domain(); _ = try ReapTests.child(of: warm); Domain.kill(warm.rec, code: 1); _ = Scheduler.pickNext(0)
            let maker = LastReferenceTests.domain()
            #expect(LastReferenceTests.call(maker, .domainCreate).status == .ok)
            let child = try Self.index(maker, LastReferenceTests.call(maker, .domainCreate).r1, .domain)
            let rec = Arena.data(Kernel.arena(.domain), child.index)
            let ctx = Arena.data(Kernel.arena(.schedContext), try Self.index(maker, LastReferenceTests.call(maker, .schedCreate, 0, 5, 4).r1, .schedContext).index)
            let t = try #require(Thread.create(domain: rec, sched: ctx, entry: 0x10000, sp: 0, arg: 0, core: 0))
            #expect(Syscall.admit(maker.table, { Kernel.arena($0) }, t, into: rec).status == .ok)
            Scheduler.enqueue(t, on: 0)
            Domain.kill(maker.rec, code: 1)
            #expect(FrameTable.state(of: t) == .allocated)                                   // swept while queued
            #expect(Scheduler.pickNext(0) == nil)
            #expect(FrameTable.state(of: t) == .free && FrameTable.state(of: ctx) == .free && Domain.state(rec) != 1)
        }
    }
}
