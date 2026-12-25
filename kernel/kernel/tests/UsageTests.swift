// [BM] What a domain uses (domain_info, what 1), on the host: its threads' time, by a clock the test moves, and the pages in its tables. The pages are held
// against the tables themselves, here and, for any order of steps and on two cores, in RangeWalkTests and ResizeTests; the time's races are the model
// checker's (Model/CpuTimeModel.swift).
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct UsageTests {
        typealias D = DomainTests
        static let page: UInt64 = 4096
        /// The pages the tables have in `[va, va + pages)`.
        static func inTables(_ d: UInt64, _ va: UInt64, _ pages: UInt64) -> UInt64 {
            (0..<pages).reduce(0) { $0 + (Crucible.translate(Domain.root(d), va + $1 * page) == nil ? 0 : 1) }
        }

        static func time(_ w: IpcTests.World, _ h: UInt64) -> UInt64 { #expect(KillTests.s(w, .domainInfo, h, 1) == 0); return KillTests.r1(w) }

        /// A thread's time is charged while it has a core, asked for while it runs or not, and stays its domain's when it has ended, by a kill or by itself.
        @Test(arguments: [true, false]) func timeIsChargedWhileAThreadHasACore(killed: Bool) throws {
            let w = IpcTests.world()
            let k = KillTests.child(w)
            #expect(k.core != 0 && Self.time(w, k.handle) == 0)
            unsafe Crucible.clock += 700
            #expect(Self.time(w, k.handle) == 700)                                                  // the stretch it is in
            #expect(KillTests.inChild(k, .signalCreate) == .resume)
            let sig = Crucible.readWord(k.frame + 8)
            unsafe Crucible.clock += 50
            #expect(KillTests.inChild(k, .signalWait, sig, 1, 0) == .idle)                          // it sleeps
            unsafe Crucible.clock += 9_000
            #expect(Self.time(w, k.handle) == 750)
            if !killed {
                #expect(Scheduler.wake(k.thread))
                Crucible.hostCore = k.core
                #expect(Kernel.begin(core: k.core, frame: k.frame) == .resume)
                unsafe Crucible.clock += 25
                #expect(KillTests.inChild(k, .threadExit, 6) == .idle)
                #expect(TimeWords.ran(k.thread) == 0 && Self.time(w, k.handle) == 775)              // its domain's now, and once
            }
            #expect(KillTests.s(w, .domainKill, k.handle, 4) == 0)
            unsafe Crucible.clock += 9_000
            Crucible.hostCore = k.core
            if killed { #expect(Kernel.begin(core: k.core, frame: k.frame) == .idle) }              // discarded, without a turn
            #expect(KillTests.info(w, k).state == 2 && Self.time(w, k.handle) == (killed ? 750 : 775))
        }

        @Test func aPageCountsWhileItIsInTheTables() throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create()), o = D.object(arena, pages: 200), va = D.map(d, o).1
            #expect(Domain.pagesPresent(d) == 0)                                                    // mapped and not touched
            for p in 0..<150 as Range<UInt64> { #expect(Domain.fault(d, va + p * Self.page, want: .write)) }
            #expect(Domain.fault(d, va, want: .read) && Domain.pagesPresent(d) == 150)              // there already: once
            #expect(Domain.protect(d, va: va, pages: 200, access: .read) == .ok && Domain.pagesPresent(d) == 150)
            #expect(Domain.unmap(d, va: va + 100 * Self.page, pages: 80) == .ok)                    // 50 of them were there
            #expect(Domain.pagesPresent(d) == 100 && Self.inTables(d, va, 200) == 100)
            let e = D.object(arena, pages: 7, eager: true)
            let (st, vb) = D.map(d, e, eager: true)
            #expect(st == .ok && Domain.pagesPresent(d) == 107)                                     // there from the start
            #expect(Domain.unmap(d, va: vb, pages: 7) == .ok && Domain.unmap(d, va: va, pages: 200) == .ok && Domain.pagesPresent(d) == 0)
        }

        @Test func aSharedPageCountsWhereverItIsMapped() throws {
            let (arena, _) = D.world()
            let a = try #require(Domain.create()), b = try #require(Domain.create()), o = D.object(arena, pages: 3)
            let va = D.map(a, o).1, again = D.map(a, o).1, vb = D.map(b, o).1
            for p in 0..<3 as Range<UInt64> { for (d, v) in [(a, va), (a, again), (b, vb)] { #expect(Domain.fault(d, v + p * Self.page, want: .write)) } }
            #expect(Domain.pagesPresent(a) == 6 && Domain.pagesPresent(b) == 3)
            #expect(Domain.unmap(a, va: va, pages: 3) == .ok && Domain.pagesPresent(a) == 3 && Domain.pagesPresent(b) == 3)
        }

        @Test func aTouchThatFindsNoFrameAndADevicesPageCountNothing() throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create()), hole = D.object(arena, pages: 1), there = D.object(arena, pages: 1, eager: true)
            let v = D.map(d, hole).1, w = D.map(d, there, hint: 0x4000_0000).1
            let (st, dev) = Domain.mapDevice(d, firstPage: 1 << 30, objectPages: 2, offset: 0, pages: 2, hint: 0, access: D.rw, ceiling: D.rw)
            #expect(st == .ok && Domain.fault(d, dev, want: .read) && Self.inTables(d, dev, 2) == 1 && Domain.pagesPresent(d) == 0)
            #expect(Domain.unmap(d, va: dev, pages: 2) == .ok && Domain.pagesPresent(d) == 0)
            while FrameTable.alloc() != nil {}
            #expect(!Domain.fault(d, v, want: .write) && Domain.pagesPresent(d) == 0)               // no frame for the page
            let filled = Domain.fault(d, w, want: .write)                                           // it has its frame; its table may have none
            #expect(Domain.pagesPresent(d) == Self.inTables(d, w, 1) && filled == (Self.inTables(d, w, 1) == 1))
        }

        @Test func theCallGivesItAndAnEndedDomainHasNone() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            typealias L = LastReferenceTests
            let maker = L.domain(), hc = L.call(maker, .domainCreate).r1, m = L.call(maker, .memCreate, 5, 0).r1
            guard case .entry(let e) = CapTable.find(maker.table, Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { Issue.record("no domain"); return }
            let rec = Arena.data(Kernel.arena(.domain), e.index), at = L.call(maker, .vmMap, hc, m, 0, 5 * Self.page, 0, 3)
            #expect(at.status == .ok)
            for p in 0..<4 as Range<UInt64> { #expect(Domain.fault(rec, at.r1 + p * Self.page, want: .write)) }
            let uses = L.call(maker, .domainInfo, hc, 1), plain = L.call(maker, .domainInfo, hc)
            #expect(uses.status == .ok && uses.r1 == 0 && uses.r2 == 4)
            #expect(plain.status == .ok && plain.r1 == 0 && plain.r2 == 0 && plain.r3 == 0)
            #expect(L.call(maker, .domainInfo, hc, 2).status == .invalid && L.call(maker, .domainInfo, hc, ~0).status == .invalid)
            let blind = L.give(maker, hc, L.all & ~Rights.inspect.bits, to: maker)
            #expect(L.call(maker, .domainInfo, blind, 1).status == .noRights)
            #expect(L.call(maker, .domainKill, hc, 3).status == .ok)
            let after = L.call(maker, .domainInfo, hc, 1)
            #expect(L.call(maker, .domainInfo, hc).r1 == 2 && after.status == .ok && after.r2 == 0)  // its handle is still open
        }
    }
}
