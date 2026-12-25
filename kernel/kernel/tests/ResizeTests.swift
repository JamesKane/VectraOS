// [BM] Resizes of one Memory against each other and against what uses its pages (design 04 section 6): two domains map it, two host threads stand
// for two cores. However they interleave, afterwards every mapping names the page the object holds there, the object holds none past its
// size, and every frame comes back. The checks that need one particular order make it with `duringUnmap`, not with time.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct ResizeTests {
        typealias Dom = LastReferenceTests.Dom
        static let pages: UInt64 = 8
        /// One memory in two domains, each with a handle that may resize and supply it, mapped over its whole reach.
        struct Pair { var a: Dom, b: Dom, ha: UInt64, hb: UInt64, va: UInt64, vb: UInt64, header: UInt32 }

        static func pair(flags: UInt64) -> Pair {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let a = LastReferenceTests.domain(), b = LastReferenceTests.domain()
            let ep = LastReferenceTests.call(a, .endpointCreate).r1
            let made = LastReferenceTests.call(a, .memCreate, pages, flags, pages, ep)
            #expect(made.status == .ok)
            let hb = LastReferenceTests.give(a, made.r1, ~0, to: b)
            guard case .entry(let e) = CapTable.find(a.table, Handle(raw: made.r1), kind: .memory, need: Rights(bits: 0)) else { fatalError("no memory") }
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), e.index))
            let rw = Access(bits: 3)
            let (sa, va) = Domain.map(a.rec, header: h, objectPages: pages, offset: 0, pages: pages, hint: 0, access: rw, ceiling: rw, eager: false)
            let (sb, vb) = Domain.map(b.rec, header: h, objectPages: pages, offset: 0, pages: pages, hint: 0, access: rw, ceiling: rw, eager: false)
            #expect(sa == .ok && sb == .ok)
            var p: UInt64 = 0
            while p < pages {                                                  // the tables and index nodes are there from the start
                if flags & 8 == 0 { #expect(Domain.fault(a.rec, va + p * 4096, want: .write) && Domain.fault(b.rec, vb + p * 4096, want: .write)) }
                p += 1
            }
            Cores.touchFreeFrames()
            return Pair(a: a, b: b, ha: made.r1, hb: hb, va: va, vb: vb, header: h)
        }

        /// The pages wrong now, with nothing running: a mapping that names a frame the object does not hold there, or a page past the size; and a
        /// domain whose count of its pages is not what its tables have.
        static func wrong(_ x: Pair) -> Int {
            var bad = 0, p: UInt64 = 0
            let size = MemoryObject.size(x.header)
            while p < pages {
                let f = CorePages.lookup(x.header, p)
                if p >= size, f != 0 { bad += 1 }
                for (rec, va) in [(x.a.rec, x.va), (x.b.rec, x.vb)] {
                    if let t = Crucible.translate(Domain.root(rec), va + p * 4096), t.pa != UInt64(f) << 12 || f == 0 { bad += 1 }
                }
                p += 1
            }
            for (rec, va) in [(x.a.rec, x.va), (x.b.rec, x.vb)] where Domain.pagesPresent(rec) != UsageTests.inTables(rec, va, pages) { bad += 1 }
            return bad
        }

        @Test func twoCoresResizingAndTouchingLeaveNoMappingOfAFreedPage() {
            let x = Self.pair(flags: 4)
            var bad = 0, odd = 0
            for round in 0..<1500 {
                Cores.two { k in
                    let d = k == 0 ? x.a : x.b, h = k == 0 ? x.ha : x.hb, va = k == 0 ? x.va : x.vb
                    for step in 0..<4 {
                        let to = (step + round + k) & 1 == 0 ? Self.pages : UInt64(1 + k)
                        let s = LastReferenceTests.call(d, .mem, 0, h, to).status
                        if s != .ok && s != .busy { Cores.count(Cores.meet + 8) }
                        for p in 0..<Self.pages { _ = Domain.fault(d.rec, va + p * 4096, want: .write) }
                    }
                }
                bad += Self.wrong(x)
                odd += Int(Cores.read(Cores.meet + 8))
                if bad != 0 { break }
            }
            #expect(bad == 0 && odd == 0)
            // Shrunk to one page and touched again, it holds what one page needs: nothing was lost on the way.
            #expect(LastReferenceTests.call(x.a, .mem, 0, x.ha, 1).status == .ok)
            let one = FrameTable.freeFrames
            #expect(LastReferenceTests.call(x.a, .mem, 0, x.ha, Self.pages).status == .ok)
            for p in 1..<Self.pages { #expect(Domain.fault(x.a.rec, x.va + p * 4096, want: .write)) }
            #expect(FrameTable.freeFrames == one - (Self.pages - 1))
            #expect(LastReferenceTests.call(x.a, .mem, 0, x.ha, 1).status == .ok && FrameTable.freeFrames == one && FrameTable.balanced)
        }

        @Test func aSupplyThatMeetsAShrinkLeavesNoPagePastTheSize() {
            let x = Self.pair(flags: 12)
            let src = LastReferenceTests.call(x.a, .memCreate, Self.pages, 1).r1
            var bad = 0
            for _ in 0..<1500 {
                #expect(LastReferenceTests.call(x.b, .mem, 0, x.hb, Self.pages).status == .ok)
                Cores.two { k in
                    if k == 0 { _ = LastReferenceTests.call(x.a, .mem, 1, x.ha, 0, src, 0, Self.pages) } else { _ = LastReferenceTests.call(x.b, .mem, 0, x.hb, 1) }
                }
                bad += Self.wrong(x)
                if bad != 0 { break }
            }
            #expect(bad == 0)
        }

        @Test func whileAShrinkTakesPagesAwayNothingLetsOneBackIn() {
            let x = Self.pair(flags: 4)
            nonisolated(unsafe) var seen: [Bool] = []
            unsafe Crucible.duringUnmap = {                                   // the first page the shrink unmaps: in domain a, whose lock it holds
                let grow = LastReferenceTests.call(x.b, .mem, 0, x.hb, Self.pages)
                unsafe seen.append(grow.status == .busy && grow.r1 == 2)
                unsafe seen.append(!Domain.fault(x.b.rec, x.vb + 5 * 4096, want: .read))       // still mapped there, and refused: its page is going
                unsafe seen.append(Domain.fault(x.b.rec, x.vb + 1 * 4096, want: .read))        // one that stays is as before
                unsafe seen.append(!MemoryObject.keep(x.header, upTo: 3) && MemoryObject.present(x.header, 5) == 0)
            }
            #expect(LastReferenceTests.call(x.a, .mem, 0, x.ha, 2).status == .ok)
            #expect(unsafe seen == [true, true, true, true])
            #expect(Self.wrong(x) == 0 && Crucible.translate(Domain.root(x.b.rec), x.vb + 5 * 4096) == nil)
            #expect(LastReferenceTests.call(x.b, .mem, 0, x.hb, Self.pages).status == .ok)                // done: the next resize runs
        }

        @Test func keptPagesRefuseAShrinkAndLeaveTheSize() {
            let x = Self.pair(flags: 4)
            #expect(MemoryObject.keep(x.header, upTo: Self.pages))
            let r = LastReferenceTests.call(x.a, .mem, 0, x.ha, 1)
            #expect(r.status == .busy && r.r1 == Self.pages && MemoryObject.size(x.header) == Self.pages)
            MemoryObject.letGo(x.header)
            #expect(LastReferenceTests.call(x.a, .mem, 0, x.ha, 1).status == .ok)
            #expect(!MemoryObject.keep(x.header, upTo: 2))
        }
    }
}
