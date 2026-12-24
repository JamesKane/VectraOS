// [BM] Resizable and Paged memory on the host (design 04 section 6): grow, shrink and its bus error, a hole in a Paged memory as a call on its
// pager, supply and resume. Sequenced by calls, never by time.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct PagerTests {
        typealias W = IpcTests.World
        static let bus = Status.invalid.rawValue

        /// A memory made with `flags`, mapped (read, write) into a fresh child over its whole reach. The child's address of its first page.
        static func world(flags: UInt64, pages: UInt64, max: UInt64) -> (w: W, mem: UInt64, k: KillTests.Child, va: UInt64, header: UInt32) {
            let w = IpcTests.world()
            #expect(KillTests.s(w, .memCreate, pages, flags, max, w.badge) == 0)
            let mem = KillTests.r1(w)
            let k = KillTests.child(w)
            #expect(KillTests.s(w, .vmMap, k.handle, mem, 0, max * 4096, 0, 3) == 0)
            let va = KillTests.r1(w)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: mem), kind: .memory, need: Rights(bits: 0)) else { Issue.record("memory"); return (w, mem, k, va, 0) }
            return (w, mem, k, va, MemoryObject.header(Arena.data(Kernel.arena(.memory), e.index)))
        }

        /// The child touches `address`: what the kernel does with it.
        static func touch(_ k: KillTests.Child, _ address: UInt64, write: Bool = false) -> Resume {
            Crucible.hostCore = k.core
            return Kernel.enter(core: k.core, cause: .fault(address: address, write: write, translation: true, syndrome: 0), frame: k.frame)
        }

        @Test func growThenTouchFillsWithZeros() {
            let (w, mem, k, va, h) = Self.world(flags: 4, pages: 1, max: 4)
            #expect(KillTests.s(w, .mem, 0, mem, 3) == 0 && KillTests.r1(w) == 1)               // resize to 3: the old size comes back
            #expect(Self.touch(k, va + 2 * 4096) == .resume)
            #expect(CorePages.lookup(h, 2) != 0)
        }

        @Test func aTouchPastTheSizeIsABusErrorCall() {
            let (w, _, k, va, _) = Self.world(flags: 4, pages: 2, max: 4)
            #expect(KillTests.s(w, .faultBind, k.handle, w.badge) == 0)
            #expect(Self.touch(k, va + 3 * 4096) == .idle)                                       // blocked in a fault call, not filled
            #expect(Thread.state(k.thread) == .blocked)
            _ = w
        }

        @Test func shrinkTakesTheFramesAndGrowFillsNewZeros() {
            let (w, mem, k, va, h) = Self.world(flags: 4, pages: 3, max: 4)
            #expect(Self.touch(k, va + 2 * 4096) == .resume)
            let frame = CorePages.lookup(h, 2)
            #expect(frame != 0)
            Crucible.writeWord(UInt64(frame) << 12, 0x1234)
            #expect(KillTests.s(w, .mem, 0, mem, 1) == 0 && KillTests.r1(w) == 3)
            #expect(CorePages.lookup(h, 2) == 0)
            #expect(KillTests.s(w, .mem, 0, mem, 3) == 0)                                        // grown again: nothing of the old page is left
            #expect(Self.touch(k, va + 2 * 4096) == .resume)
            let again = CorePages.lookup(h, 2)
            #expect(again != 0 && Crucible.readWord(UInt64(again) << 12) == 0)
        }

        @Test func resizeNeedsTheRightAndStaysInsideTheMaximum() {
            let (w, mem, _, _, _) = Self.world(flags: 4, pages: 1, max: 2)
            #expect(KillTests.s(w, .mem, 0, mem, 3) == Self.bus)
            #expect(KillTests.s(w, .mem, 0, mem, 0) == Self.bus)
            #expect(KillTests.s(w, .memCreate, 1, 0) == 0)
            #expect(KillTests.s(w, .mem, 0, KillTests.r1(w), 1) == Status.noRights.rawValue)      // a fixed memory has no RESIZE
            #expect(KillTests.s(w, .memCreate, 1, 5, 2) == Self.bus)                              // eager and resizable together
        }

        @Test func aHoleInAPagedMemoryIsACallOnItsPager() {
            let (w, _, k, va, _) = Self.world(flags: 8, pages: 4, max: 4)
            #expect(Self.touch(k, va + 2 * 4096) == .idle)
            #expect(KillTests.s(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == 0)
            #expect(Crucible.readWord(w.fs + 16) == Ipc.pageTag && Crucible.readWord(w.fs + 24) == 4 | Ipc.kernelOrigin && Crucible.readWord(w.fs + 32) == 0xb0b)
            #expect(UserMemory.read(w.dom, w.base + 0x400, words: 4, to: Thread.messageAddress(w.server)))
            let m = Thread.messageAddress(w.server)
            #expect(Crucible.readWord(m) == Thread.selfIndex(k.thread) | Thread.selfGeneration(k.thread) << 24)
            #expect(Crucible.readWord(m + 8) == 2 && Crucible.readWord(m + 16) == 1 && Crucible.readWord(m + 24) == 0)
        }

        @Test func supplyThenReplyResumesAndASecondTouchNeverReachesThePager() {
            let (w, mem, k, va, h) = Self.world(flags: 8, pages: 4, max: 4)
            #expect(KillTests.s(w, .memCreate, 1, 1) == 0); let src = KillTests.r1(w)       // the pager's staging page, eager
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: src), kind: .memory, need: Rights(bits: 0)) else { Issue.record("src"); return }
            let sf = CorePages.lookup(MemoryObject.header(Arena.data(Kernel.arena(.memory), e.index)), 0)
            Crucible.writeWord(UInt64(sf) << 12, 0xfeed)
            #expect(Self.touch(k, va + 1 * 4096) == .idle)
            let t = FaultTests.take(w)
            #expect(KillTests.s(w, .mem, 1, mem, 1, src, 0, 1) == 0 && KillTests.r1(w) == 1)
            #expect(KillTests.s(w, .mem, 1, mem, 1, src, 0, 1) == 0 && KillTests.r1(w) == 0)     // already there: left alone
            #expect(FaultTests.reply(w, t.token, tag: 0) == 0)
            #expect(Thread.state(k.thread) == .ready)
            Crucible.hostCore = k.core; #expect(Kernel.begin(core: k.core, frame: k.frame) == .resume)
            #expect(Self.touch(k, va + 1 * 4096) == .resume)                                    // the retry maps it: no second call
            let f = CorePages.lookup(h, 1)
            #expect(f != 0 && Crucible.readWord(UInt64(f) << 12) == 0xfeed)
        }

        /// An endpoint outlives the domain that made it, whose index the next domain made gets. That one did not make the endpoint: its page
        /// faults are its pager's to answer, not bus errors.
        @Test func aDomainWithThePagersMakersIndexStillReachesThePager() {
            let w = IpcTests.world()
            CapTable.setCounting(Domain.capTable(w.dom), true)
            let maker = LastReferenceTests.domain(), index = Domain.selfIndex(maker.rec) - 1
            let ep = LastReferenceTests.call(maker, .endpointCreate).r1
            let here = LastReferenceTests.give(maker, ep, ~0, to: .init(rec: w.dom, table: Domain.capTable(w.dom)))
            Domain.kill(maker.rec, code: 1)
            let domains = Kernel.arena(.domain)
            #expect(Arena.isFree(domains, index))
            Crucible.writeWord(domains + 2 * 8, index)                                           // the arena's hint: the next one made takes this slot
            #expect(KillTests.s(w, .memCreate, 2, 8, 0, here) == 0); let mem = KillTests.r1(w)
            let k = KillTests.child(w)
            #expect(k.domain == index)
            #expect(KillTests.s(w, .vmMap, k.handle, mem, 0, 2 * 4096, 0, 3) == 0); let va = KillTests.r1(w)
            #expect(Self.touch(k, va + 4096) == .idle)
            #expect(KillTests.s(w, .ipcRecv, here, w.base + 0x400, 8) == 0)
            #expect(Crucible.readWord(w.fs + 16) == Ipc.pageTag)
        }

        @Test func supplyNeedsAPagedMemoryAndAnInsideRange() {
            let (w, mem, _, _, _) = Self.world(flags: 8, pages: 2, max: 2)
            #expect(KillTests.s(w, .memCreate, 1, 1) == 0); let src = KillTests.r1(w)
            #expect(KillTests.s(w, .mem, 1, mem, 2, src, 0, 1) == Self.bus)                      // past the size
            #expect(KillTests.s(w, .mem, 1, mem, 0, src, 0, 2) == Self.bus)                      // past the source
            #expect(KillTests.s(w, .mem, 1, src, 0, src, 0, 1) == Status.noRights.rawValue)       // not a pager's handle
            #expect(KillTests.s(w, .mem, 2) == Status.unsupported.rawValue)
        }
    }
}
