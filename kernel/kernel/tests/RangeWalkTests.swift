// [BM] The walks of a range (vm_unmap, vm_protect, a shrink, a domain's end) on the host: they look at what is there, not at every page of the
// range, and give the domain's lock back on the way. What a touch, a copy, a map or another unmap does in such a gap is done here between two holds of one
// call: each address is as it was before the call or as it is after it, and nothing the call has passed is touched again.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct RangeWalkTests {
        typealias D = DomainTests
        static let page: UInt64 = 4096
        static func here(_ d: UInt64, _ va: UInt64) -> Bool { Crucible.translate(Domain.root(d), va) != nil }
        static func finish(_ d: UInt64, _ c: inout Domain.Cut) { while !c.done { if let gone = Domain.unmapSome(d, &c) { MemoryObject.release(gone) } } }
        static func touchAll(_ d: UInt64, _ va: UInt64, _ n: UInt64) { for p in 0..<n { #expect(Domain.fault(d, va + p * page, want: .read)) } }

        @Test func inAGapTheDonePartIsFreeAndTheRestIsStillMapped() throws {
            let (arena, _) = D.world()
            let free = FrameTable.freeFrames, d = try #require(Domain.create())
            let o = D.object(arena, pages: 200), va = D.map(d, o).1, buf = FrameTable.alloc()!
            Self.touchAll(d, va, 200)
            var c = try #require(Domain.cut(d, va, va + 200 * Self.page))
            #expect(Domain.unmapSome(d, &c) == nil && !c.done && c.at > va && c.at < va + 200 * Self.page)      // one hold is not the whole range
            let at = c.at
            // The part done: nothing is mapped, so a touch and a copy are refused as after the call. The part to come: the old mapping, whole.
            #expect(!Domain.fault(d, at - Self.page, want: .read) && !UserMemory.write(d, va, words: 1, from: buf) && Domain.find(d, at - 1) == nil)
            #expect(UserMemory.write(d, at, words: 1, from: buf) && Domain.find(d, at)?.mapping.offset == (at - va) / Self.page)
            // A map lands in the free part, by its own choice or by ours, and the rest of the call leaves it alone.
            let n = D.object(arena, pages: 2), low = D.map(d, n)
            #expect(low.0 == .ok && low.1 == va && D.map(d, n, hint: va + 10 * Self.page).0 == .ok && D.map(d, n, hint: at).0 == .invalid)
            Self.touchAll(d, va, 2); Self.touchAll(d, va + 10 * Self.page, 2)
            Self.finish(d, &c)
            for p in 0..<200 as Range<UInt64> { #expect(Self.here(d, va + p * Self.page) == (p < 2 || (10..<12).contains(p))) }
            #expect(Domain.mappingCount(d) == 2)
            #expect(Domain.unmap(d, va: va, pages: 200) == .ok && Domain.mappingCount(d) == 0)
            MemoryObject.destroy(arena, o.index, generation: Arena.liveGeneration(arena, o.index)!); MemoryObject.destroy(arena, n.index, generation: Arena.liveGeneration(arena, n.index)!)
            FrameTable.free(buf)
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == free)
        }

        /// A range that takes one end of a mapping needs no slot, even for a while: the list may be full. One inside a mapping needs one, and is
        /// refused before anything changes.
        @Test func onlyASplitNeedsASlot() throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create())
            let o = D.object(arena, pages: 300), va = Domain.firstMappable + 4096 * Self.page
            #expect(D.map(d, o, hint: va).0 == .ok)
            Self.touchAll(d, va, 300)
            let n = D.object(arena, pages: 1)
            for i in 0..<(Domain.capacity - 1) { #expect(D.map(d, n, hint: va + (300 + i * 2) * Self.page).0 == .ok) }
            #expect(D.map(d, n).0 == .noMemory)                                                     // full
            #expect(Domain.unmap(d, va: va + 100 * Self.page, pages: 100) == .noMemory)
            for p in 0..<300 as Range<UInt64> { #expect(Self.here(d, va + p * Self.page)) }
            #expect(Domain.unmap(d, va: va, pages: 80) == .ok && Domain.unmap(d, va: va + 200 * Self.page, pages: 103) == .ok)      // its head; its tail and the next two
            for p in 0..<300 as Range<UInt64> { #expect(Self.here(d, va + p * Self.page) == (80..<200).contains(p)) }
            #expect(Domain.mappingCount(d) == Domain.capacity - 2)
            let left = try #require(Domain.find(d, va + 80 * Self.page)?.mapping)
            #expect(left.va == va + 80 * Self.page && left.pages == 120 && left.offset == 80)
        }

        @Test func aWalkLooksAtWhatIsThereAndNotAtTheRange() throws {
            let (_, _) = D.world()
            let d = try #require(Domain.create()), pages: UInt64 = 1 << 24, rw = D.rw                      // 64 GiB of a window, three pages of it touched
            let (st, va) = Domain.mapDevice(d, firstPage: 1 << 30, objectPages: pages, offset: 0, pages: pages, hint: 0, access: rw, ceiling: rw)
            #expect(st == .ok)
            for p in [0, 5_000_000, pages - 1] { #expect(Domain.fault(d, va + p * Self.page, want: .read)) }
            Crucible.looks = 0
            #expect(Domain.protect(d, va: va, pages: pages, access: .read) == .ok)
            #expect(Crucible.looks < 10_000 && Crucible.translate(Domain.root(d), va)?.access.canWrite == false)
            Crucible.looks = 0
            #expect(Domain.unmap(d, va: va, pages: pages) == .ok)
            #expect(Crucible.looks < 10_000 && Domain.mappingCount(d) == 0)
            for p in [0, 5_000_000, pages - 1] { #expect(!Self.here(d, va + p * Self.page)) }
        }

        /// vm_protect changes the mapping first and the pages after: in a gap a touch gets what the new access allows at once.
        @Test func aTouchInAProtectsGapHasTheNewAccess() throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create())
            let o = D.object(arena, pages: 200), va = D.map(d, o, access: D.ro).1, end = va + 200 * Self.page, buf = FrameTable.alloc()!
            Self.touchAll(d, va, 200)
            #expect(!UserMemory.write(d, va, words: 1, from: buf))
            #expect(Domain.protectLocked(d, va: va, pages: 200, access: D.rw) == .ok)
            let at = Domain.refresh(d, from: va, to: end)
            #expect(at > va && at < end)
            #expect(UserMemory.write(d, va + 199 * Self.page, words: 1, from: buf))                    // not come to yet
            #expect(Domain.protect(d, va: at, pages: 2, access: D.ro) == .ok)                           // another call has the last word on its pages
            var v = at
            while v < end { v = Domain.refresh(d, from: v, to: end) }
            for p in 0..<200 as Range<UInt64> {
                let t = Crucible.translate(Domain.root(d), va + p * Self.page), late = va + p * Self.page >= at && va + p * Self.page < at + 2 * Self.page
                #expect(t?.access == (late ? D.ro : D.rw))
            }
        }

        /// Whatever way a page becomes executable, what was written to it before is made visible to instruction fetch first: touched through an
        /// executable mapping made before or after the write, turned from writable to executable, or asked for again.
        @Test func aPageIsSyncedBeforeItBecomesExecutable() throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create()), n: UInt64 = 200, all = Access(bits: 7), buf = FrameTable.alloc()!
            let o = D.object(arena, pages: n)
            func fresh() { Crucible.cleaned = []; Crucible.synced = []; Crucible.unsynced = 0; Crucible.syncs = (0, 0) }
            func pages(_ r: Range<UInt64>) -> Set<UInt64> { Set(r.map { UInt64(MemoryObject.present(o.header, $0)) << 12 }) }
            // Written through one mapping after the executable one was made, and touched there only then.
            let w = D.map(d, o).1, x = D.map(d, o, access: D.rx, ceiling: all).1
            fresh()
            for p in 0..<n { #expect(UserMemory.write(d, w + p * Self.page, words: 1, from: buf)) }
            #expect(Crucible.synced.isEmpty)
            Self.touchAll(d, x, n)
            #expect(Crucible.unsynced == 0 && Crucible.synced == pages(0..<n) && Crucible.syncs == (Int(n), 0))
            // Written again there: the program asks by a vm_protect that changes nothing else.
            fresh()
            #expect(Domain.protect(d, va: x + 10 * Self.page, pages: 100, access: D.rx) == .ok)
            #expect(Crucible.unsynced == 0 && Crucible.synced == pages(10..<110) && Crucible.syncs == (0, 2))      // one for each hold's pages
            fresh()
            #expect(Domain.protect(d, va: x + 7 * Self.page, pages: 1, access: D.rx) == .ok)
            #expect(Crucible.unsynced == 0 && Crucible.synced == pages(7..<8) && Crucible.syncs == (1, 0))         // by its address
            // One mapping, writable and then executable, over more pages than one hold does.
            let j = D.map(d, o, access: D.rw, ceiling: all).1
            for p in 0..<n { #expect(UserMemory.write(d, j + p * Self.page, words: 1, from: buf)) }
            fresh()
            #expect(Domain.protect(d, va: j, pages: n, access: D.rx) == .ok)
            #expect(Crucible.unsynced == 0 && Crucible.synced == pages(0..<n) && Crucible.syncs == (0, 4))
            fresh()                                                                                    // nothing executable: nothing to do
            #expect(Domain.protect(d, va: j, pages: n, access: D.rw) == .ok && Crucible.synced.isEmpty)
        }

        /// Two unmaps, maps and touches in any order, one hold of the lock at a time, against a list of what each page should be.
        @Test(arguments: 1...6 as ClosedRange<UInt64>) func anyOrderOfHoldsLeavesListAndTablesTogether(seed: UInt64) throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create()), span: UInt64 = 1024, base = Domain.firstMappable
            var x = seed &* 0x9e37_79b9_7f4a_7c15
            func random(_ n: UInt64) -> UInt64 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x % n }
            let o = D.object(arena, pages: span)
            var model = [UInt64](repeating: ~0, count: Int(span))                                    // the object's page mapped there, or none
            var cuts: [Domain.Cut] = []
            func clear(_ a: UInt64, _ b: UInt64) { var v = a; while v < b { model[Int((v - base) / Self.page)] = ~0; v += Self.page } }
            for _ in 0..<400 {
                switch random(4) {
                case 0:
                    let n = 1 + random(300), at = random(span - n), off = random(span - n)
                    if D.map(d, o, offset: off, pages: n, hint: base + at * Self.page).0 == .ok { for p in 0..<n { model[Int(at + p)] = off + p } }
                case 1 where cuts.count < 2:
                    let n = 1 + random(500), at = base + random(span - n) * Self.page
                    if let c = Domain.cut(d, at, at + n * Self.page) { cuts.append(c) }
                case 2:
                    for _ in 0..<60 { let p = random(span); #expect(Domain.fault(d, base + p * Self.page, want: .read) == (model[Int(p)] != ~0)) }
                default:
                    guard !cuts.isEmpty else { break }
                    let i = Int(random(UInt64(cuts.count))), was = cuts[i]
                    if let gone = Domain.unmapSome(d, &cuts[i]) { MemoryObject.release(gone) }
                    if cuts[i].top < was.top { clear(cuts[i].top, was.top) }
                    if cuts[i].at > was.at { clear(was.at, cuts[i].at) }
                    if cuts[i].done { cuts.remove(at: i) }
                }
                var present: UInt64 = 0
                for p in 0..<span {
                    let va = base + p * Self.page, m = Domain.find(d, va)?.mapping, want = model[Int(p)]
                    if Self.here(d, va) { present += 1 }
                    if (m.map { $0.offset + (va - $0.va) / Self.page } ?? ~0) != want || (want == ~0 && Self.here(d, va)) { Issue.record("page \(p)"); return }
                }
                if Domain.pagesPresent(d) != present { Issue.record("\(Domain.pagesPresent(d)) pages counted, \(present) there"); return }
            }
            for i in cuts.indices { Self.finish(d, &cuts[i]) }
            Domain.destroy(d)
            for p in 0..<span { let f = MemoryObject.present(o.header, p); if f != 0 { #expect(CoreFrames.mapRefs(f) == 0) } }
        }

        /// On two host threads: one unmaps and maps again a range that takes many holds, the other touches and copies all over it, and maps wherever
        /// there is room. No frame is lost, and none that somebody maps is free.
        @Test func anUnmapAndTouchesMeetOnTwoCores() throws {
            let (arena, _) = D.world()
            let d = try #require(Domain.create())
            let o = D.object(arena, pages: 300), n = D.object(arena, pages: 3), va = Domain.firstMappable + 64 * Self.page, buf = FrameTable.alloc()!
            Cores.touchFreeFrames()
            let done = Cores.meet + 8, bad = Cores.meet + 16; Crucible.writeWord(done, 0); Crucible.writeWord(bad, 0)
            Cores.two { k in
                if k == 0 {
                    for _ in 0..<40 {
                        if Domain.map(d, header: o.header, objectPages: 300, offset: 0, pages: 300, hint: va, access: D.rw, ceiling: D.rw, eager: false).0 == .ok {
                            for p in 0..<300 as Range<UInt64> where p % 3 != 0 { _ = Domain.fault(d, va + p * Self.page, want: .write) }
                        }
                        if Domain.unmap(d, va: va, pages: 300) != .ok { Cores.count(bad) }
                    }
                    Cores.count(done)
                    return
                }
                var p: UInt64 = 0
                while Cores.read(done) == 0 {
                    p = (p + 77) % 300
                    _ = UserMemory.write(d, va + p * Self.page, words: 4, from: buf)
                    let (st, at) = D.map(d, n, hint: p % 5 == 0 ? va + p * Self.page : 0)
                    if st == .ok { _ = Domain.fault(d, at, want: .write); if Domain.unmap(d, va: at, pages: 3) != .ok { Cores.count(bad) } }
                }
            }
            #expect(Cores.read(bad) == 0 && Domain.mappingCount(d) == 0 && Domain.pagesPresent(d) == 0)
            for p in 0..<400 as Range<UInt64> { #expect(!Self.here(d, Domain.firstMappable + p * Self.page)) }
            for p in 0..<300 as Range<UInt64> { let f = MemoryObject.present(o.header, p); if f != 0 { #expect(CoreFrames.mapRefs(f) == 0) } }
        }
    }
}
