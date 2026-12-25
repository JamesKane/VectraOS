// [BM] A domain's reap and the end of its arena slot, on two cores: the maker's sweep destroys the slot of a domain another core is reaping
// (its last thread was discarded there). The record, its table and its index last until the reap is done, whichever comes first. Once they
// did not: the state said dead at the reap's first step, so the sweep freed the record under it, the next frame handed out was that one, zeroed,
// and the reap read an address-space root of 0 (the amd64 panic: vector 6 in Domain.unmapPages). Also: a reaped domain maps nothing, and an
// address range that does not fit in 64 bits is refused.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct ReapTests {
        typealias Dom = LastReferenceTests.Dom
        struct Child { var handle: UInt64, index: UInt64, rec: UInt64, thread: UInt64 }

        /// A domain `maker` made, with `pages` pages mapped and touched, and one thread queued on core 0.
        static func child(of maker: Dom, pages: UInt64 = 3) throws -> Child {
            let hc = LastReferenceTests.call(maker, .domainCreate).r1
            guard case .entry(let e) = CapTable.find(maker.table, Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { throw Missing() }
            let rec = Arena.data(Kernel.arena(.domain), e.index)
            let m = LastReferenceTests.call(maker, .memCreate, pages, 0).r1
            let map = Syscall.dispatch(table: maker.table, arena: { Kernel.arena($0) }, number: UInt64(Call.vmMap.rawValue), hc, m, 0, pages * 4096, 0, 3, domain: maker.rec)
            #expect(map.status == .ok)
            var p: UInt64 = 0
            while p < pages { #expect(Domain.fault(rec, map.r1 + p * 4096, want: .write)); p += 1 }
            let t = SchedulerTests.thread(rec)
            Domain.threadAdded(rec)
            #expect(Kernel.register(t))
            Scheduler.enqueue(t, on: 0)
            return Child(handle: hc, index: e.index, rec: rec, thread: t)
        }
        struct Missing: Error {}

        /// Domains made each by the one before it, many more than a kernel stack or a depth limit of 8 would take: the first one's end is the
        /// end of all, each reaped once and nothing of them left. The deepest is over first: who watches the first one hears of the end of them all.
        @Test func aLineOfDomainsHoweverDeepEndsWithTheFirst() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let base = Kernel.arena(.domain), free = FrameTable.freeFrames
            let live = (LastReferenceTests.live(.domain), LastReferenceTests.live(.signal), LastReferenceTests.live(.memory))
            let first = LastReferenceTests.domain()
            var d = first, made: [UInt64] = [Domain.selfIndex(first.rec) - 1]
            while made.count < 40 {
                let r = LastReferenceTests.call(d, .domainCreate)
                #expect(r.status == .ok)
                guard case .entry(let e) = CapTable.find(d.table, Handle(raw: r.r1), kind: .domain, need: Rights(bits: 0)) else { throw Missing() }
                let rec = Arena.data(base, e.index)
                d = Dom(rec: rec, table: Domain.capTable(rec)); made.append(e.index)
                #expect(LastReferenceTests.call(d, .signalCreate).status == .ok && LastReferenceTests.call(d, .memCreate, 2, 1).status == .ok)
            }
            Domain.kill(first.rec, code: 3)
            for i in made { #expect(Arena.isFree(base, i)) }
            #expect((LastReferenceTests.live(.domain), LastReferenceTests.live(.signal), LastReferenceTests.live(.memory)) == live)
            #expect(FrameTable.freeFrames == free && Crucible.rootsFreedInUse == 0)
        }

        @Test func theMakersSweepDuringTheReapLeavesTheRecordUntilItIsDone() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let maker = LastReferenceTests.domain()
            let base = Kernel.arena(.domain), me = Domain.selfIndex(maker.rec)
            let c = try Self.child(of: maker)
            let table = Domain.capTable(c.rec), root = Domain.root(c.rec)
            Domain.kill(c.rec, code: 5)
            #expect(Domain.state(c.rec) == 1)                                              // its thread waits to be discarded
            var ran = false, taken: UInt64 = 0
            unsafe Crucible.duringUnmap = {                                                 // the reap is at its first page; the maker's sweep comes past on another core
                ran = true
                var line = Domain.Line()
                Domain.destroyIfOwned(.domain, base, c.index, by: me, &line)
                #expect(line.first == 0)                                                    // that reap is not this sweep's
                #expect(FrameTable.state(of: c.rec) == .allocated && FrameTable.state(of: table) == .allocated)
                #expect(!Arena.isFree(base, c.index))                                       // nor is its index anyone else's yet
                taken = FrameTable.alloc() ?? 0                                             // the next frame handed out is zeroed: it must not be the record
                #expect(taken != c.rec && Domain.root(c.rec) == root)
            }
            #expect(Scheduler.pickNext(0) == nil)                                           // the killed thread is discarded, the last: the reap
            #expect(ran)
            #expect(FrameTable.state(of: c.rec) == .free && FrameTable.state(of: table) == .free && FrameTable.state(of: root) == .free)
            #expect(Arena.isFree(base, c.index))                                            // the reap's end was the slot's last pin
            FrameTable.free(taken)
        }

        @Test func aDomainThatOutlivesItsMakersEndKeepsItsRecordAndIndexUntilItsLastThread() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let maker = LastReferenceTests.domain()
            let base = Kernel.arena(.domain)
            let c = try Self.child(of: maker)
            Domain.kill(maker.rec, code: 1)                                                  // the maker ends; the child's thread has not been discarded yet
            #expect(Domain.state(maker.rec) == 3 && Domain.state(c.rec) == 1)
            #expect(Arena.liveGeneration(base, c.index) == nil && !Arena.isFree(base, c.index))
            #expect(Scheduler.pickNext(0) == nil)
            #expect(FrameTable.state(of: c.rec) == .free && Arena.isFree(base, c.index))     // the record goes with the last thread
        }

        @Test func aReapedDomainMapsNothing() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let maker = LastReferenceTests.domain()
            let hc = LastReferenceTests.call(maker, .domainCreate).r1, m = LastReferenceTests.call(maker, .memCreate, 1, 0).r1
            #expect(LastReferenceTests.call(maker, .domainKill, hc, 3).status == .ok)
            guard case .entry(let e) = CapTable.find(maker.table, Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { throw Missing() }
            let rec = Arena.data(Kernel.arena(.domain), e.index)
            #expect(Domain.state(rec) == 3 && Domain.pagesPresent(rec) == 0)
            let map = Syscall.dispatch(table: maker.table, arena: { Kernel.arena($0) }, number: UInt64(Call.vmMap.rawValue), hc, m, 0, 4096, 0, 3, domain: maker.rec)
            #expect(map.status == .revoked && Domain.mappingCount(rec) == 0)
            #expect(Domain.mapDevice(rec, firstPage: 1, objectPages: 1, offset: 0, pages: 1, hint: 0, access: .read, ceiling: .read).0 == .revoked)
            #expect(LastReferenceTests.call(maker, .vmUnmap, hc, Domain.firstMappable, 4096).status == .ok)        // holes are no error
        }

        @Test func aRangeThatDoesNotFitIn64BitsIsInvalid() throws {
            _ = KernelTests.boot()
            let d = LastReferenceTests.domain()
            let last: UInt64 = 0xffff_ffff_ffff_f000
            #expect(Domain.unmap(d.rec, va: last, length: 4096) == .invalid)
            #expect(Domain.unmap(d.rec, va: Domain.firstMappable, length: last) == .invalid)
            #expect(Domain.protect(d.rec, va: last, length: 4096, prot: 1) == .invalid)
            #expect(Domain.protect(d.rec, va: Domain.firstMappable, length: last, prot: 1) == .invalid)
            let made = try #require(MemoryObject.create(Kernel.arena(.memory), pages: 2, eager: false))
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), made.index))
            #expect(Domain.map(d.rec, header: h, objectPages: 2, offset: 0, pages: 1, hint: last, access: .read, ceiling: .read, eager: false).0 == .invalid)
            #expect(Domain.mapDevice(d.rec, firstPage: 1, objectPages: 2, offset: 0, pages: 1, hint: last, access: .read, ceiling: .read).0 == .invalid)
            // The last page of user space is a page like any other.
            #expect(Domain.map(d.rec, header: h, objectPages: 2, offset: 0, pages: 1, hint: Crucible.userLimit - 4096, access: .read, ceiling: .read, eager: false).0 == .ok)
            #expect(Domain.map(d.rec, header: h, objectPages: 2, offset: 0, pages: 2, hint: Crucible.userLimit - 4096, access: .read, ceiling: .read, eager: false).0 == .invalid)
            #expect(Domain.unmap(d.rec, va: Crucible.userLimit - 4096, length: 4096) == .ok && Domain.mappingCount(d.rec) == 0)
        }

        @Test func aDomainThatFindsNoRoomInTheTableGivesItsFramesBack() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let maker = LastReferenceTests.domain()
            let s = LastReferenceTests.call(maker, .signalCreate).r1
            var n = 0
            while n < 100_000, LastReferenceTests.call(maker, .capCopy, s, UInt64(Rights.grant.bits)).status == .ok { n += 1 }       // until the table is full
            let free0 = FrameTable.freeFrames
            #expect(LastReferenceTests.call(maker, .domainCreate).status == .noMemory)
            #expect(FrameTable.freeFrames == free0)
        }

        /// Two kills of a domain with no thread, on two cores: one reaps it, and the other's mark never takes the reaped state back.
        @Test func twoKillsAtOnceReapOnce() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            Cores.touchFreeFrames()
            var rounds = 0, bad = 0
            while rounds < 500 {
                let d = LastReferenceTests.domain()
                let index = Domain.selfIndex(d.rec) - 1, base = Kernel.arena(.domain)
                let g = try #require(Arena.liveGeneration(base, index))
                Cores.two { k in Domain.kill(d.rec, code: UInt64(k) + 1) }
                if Domain.state(d.rec) != 3 || Domain.liveThreads(d.rec) != 0 { bad += 1; break }
                Arena.destroy(base, index, generation: g)
                if !Arena.isFree(base, index) || FrameTable.state(of: d.rec) != .free { bad += 1; break }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 500)
        }
    }
}
