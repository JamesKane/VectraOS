// [BM] A Domain's list of mappings (core/RangeList.swift) against a plain sorted array: every answer the same after any order of changes, up to the
// last slot, with frames to spare and with none; and the list under two cores, through the calls that change it.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct MappingListTests {
        typealias List = MappingList
        static let page: UInt64 = 4096, top = Domain.firstMappable + (1 << 32)

        static func mapping(_ va: UInt64, _ pages: UInt64, device: Bool = false) -> Domain.Mapping {
            Domain.Mapping(va: va, pages: pages, access: Access(bits: 3 | (device ? Access.window(type: 0).bits : 0)), ceiling: Access(bits: 3), header: 7,
                           offset: va / page & 0xffff, lease: device ? 5 : 0)
        }
        static func same(_ a: Domain.Mapping, _ b: Domain.Mapping) -> Bool {
            a.va == b.va && a.pages == b.pages && a.access == b.access && a.ceiling == b.ceiling && a.header == b.header && a.offset == b.offset && a.lease == b.lease
        }
        /// The lowest free run in a sorted array of mappings.
        static func gap(_ all: [Domain.Mapping], _ bytes: UInt64) -> UInt64? {
            var at = Domain.firstMappable
            for m in all { if m.va - at >= bytes { return at }; at = m.end }
            return top - at >= bytes ? at : nil
        }
        /// Whether the list holds just what `all` does, by every way of asking.
        static func agree(_ rec: UInt64, _ all: [Domain.Mapping], probe: UInt64) -> Bool {
            guard List.count(Domain.list(rec)) == UInt64(all.count), List.marked(Domain.list(rec)) == UInt64(all.filter { $0.access.isDevice }.count) else { return false }
            var p = List.from(Domain.list(rec), 0), i = 0
            while let at = p { guard i < all.count, same(List[Domain.list(rec), at], all[i]) else { return false }; i += 1; p = List.after(Domain.list(rec), at) }
            guard i == all.count, List.entry(Domain.list(rec), UInt64(i)) == nil else { return false }
            if i > 0 { guard let last = List.entry(Domain.list(rec), UInt64(i - 1)), same(last, all[i - 1]) else { return false } }
            let found = List.find(Domain.list(rec), probe).map { List[Domain.list(rec), $0].va }, below = List.below(Domain.list(rec), probe).map { List[Domain.list(rec), $0].va }
            return found == all.first { $0.va <= probe && probe < $0.end }?.va && below == all.last { $0.va < probe }?.va
                && List.from(Domain.list(rec), probe).map { List[Domain.list(rec), $0].va } == all.first { $0.end > probe }?.va
        }

        /// Inserts, removals and replacements at random addresses, to the last slot and back to none. `starved`: no frame is left once the list has
        /// its first chunks, so a full one has only its neighbours to give to.
        @Test(arguments: 1...3 as ClosedRange<UInt64>, [false, true]) func itAnswersAsASortedArrayDoes(seed: UInt64, starved: Bool) throws {
            _ = DomainTests.world()
            let free = FrameTable.freeFrames
            let d = try #require(Domain.create())
            var x = seed &* 0x9e37_79b9_7f4a_7c15 | 1
            func random(_ n: UInt64) -> UInt64 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x % n }
            var all: [Domain.Mapping] = [], held: [UInt64] = [], bad = 0, full = 0
            for step in 0..<20000 where bad == 0 {
                let growing = step < 15000
                if starved, all.count == Int(seed) * 1500, held.isEmpty { while let f = FrameTable.alloc() { held.append(f) } }
                let probe = Domain.firstMappable + random((1 << 20) - 3) * Self.page
                if random(16) < (growing ? 14 : 3) {
                    let m = Self.mapping(probe, 1 + random(3), device: random(20) == 0)
                    let i = all.firstIndex { $0.va > m.va } ?? all.count
                    if (i > 0 && all[i - 1].end > m.va) || (i < all.count && all[i].va < m.end) { continue }
                    if List.reserve(Domain.list(d), 1) { List.insert(Domain.list(d), m); all.insert(m, at: i) }
                    else { full += 1; if !starved, all.count != 8192 { bad += 1 } }
                } else if !all.isEmpty {
                    let i = Int(random(UInt64(all.count)))
                    guard let p = List.find(Domain.list(d), all[i].va) else { bad += 1; break }
                    if random(3) == 0 { all[i].access = Access.read; all[i].lease = 0; List.replace(Domain.list(d), p, all[i]) }
                    else { List.remove(Domain.list(d), p); all.remove(at: i) }
                }
                let bytes = (1 + random(2000)) * Self.page
                if step % 4 == 0, List.gap(Domain.list(d), bytes: bytes, from: Domain.firstMappable, to: Self.top) != Self.gap(all, bytes) { bad += 1 }
                if step % 64 == 0, !Self.agree(d, all, probe: probe) { bad += 1 }
            }
            #expect(bad == 0 && Self.agree(d, all, probe: 0))
            while let p = List.from(Domain.list(d), 0) { List.remove(Domain.list(d), p); all.removeFirst(); if all.count % 97 == 0, !Self.agree(d, all, probe: Self.top / 2) { bad += 1; break } }
            #expect(bad == 0 && List.count(Domain.list(d)) == 0 && List.marked(Domain.list(d)) == 0)
            for f in held { FrameTable.free(f) }
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == free && FrameTable.balanced)
        }

        /// Every slot can be had, wherever the last ones go: upwards, downwards, and with every second one first.
        @Test(arguments: 0..<3) func everySlotIsReached(order: Int) throws {
            _ = DomainTests.world()
            let d = try #require(Domain.create()), n = List.capacity
            var k: UInt64 = 0
            while k < n {
                let i = order == 0 ? k : order == 1 ? n - 1 - k : (k < n / 2 ? k * 2 : (n - 1 - k) * 2 + 1)
                guard List.reserve(Domain.list(d), 1) else { break }
                List.insert(Domain.list(d), Self.mapping(Domain.firstMappable + i * 2 * Self.page, 1))
                k += 1
            }
            #expect(k == 8192 && !List.reserve(Domain.list(d), 1))
            #expect(Self.agree(d, (0..<n).map { Self.mapping(Domain.firstMappable + $0 * 2 * Self.page, 1) }, probe: Domain.firstMappable))
        }

        /// With every chunk full but one, an insertion at the other end writes one entry in each chunk between, not all that they hold: at most half a
        /// chunk's in the one it goes into, and one in each of the others.
        @Test(arguments: [false, true]) func aShiftWritesOneEntryAChunk(down: Bool) throws {
            _ = DomainTests.world()
            let d = try #require(Domain.create()), l = Domain.list(d), n = List.capacity
            for i in 0..<n { #expect(List.reserve(l, 1)); List.insert(l, Self.mapping(Domain.firstMappable + (i * 4 + 1) * Self.page, 1 + i % 3, device: i % 7 == 0)) }
            var all = (0..<n).map { Self.mapping(Domain.firstMappable + ($0 * 4 + 1) * Self.page, 1 + $0 % 3, device: $0 % 7 == 0) }
            let frames = (0..<List.chunks).map { Crucible.readWord(l + (4 + $0 * 5) * 8) }
            func words() -> [UInt64] { frames.flatMap { f in (0..<512 as Range<UInt64>).map { Crucible.readWord(f + $0 * 8) } } }
            for round in 0..<200 as Range<UInt64> {
                let gone = down ? Int(round % 90) : Int(n - 1 - round % 90), at = down ? n - 100 + round % 90 : 5 + round % 90
                List.remove(l, try #require(List.find(l, all[gone].va))); all.remove(at: gone)
                let m = Self.mapping(Domain.firstMappable + at * 4 * Self.page, 1), before = words()
                guard all.allSatisfy({ $0.end <= m.va || $0.va >= m.end }) else { break }
                #expect(List.reserve(l, 1)); List.insert(l, m); all.insert(m, at: all.firstIndex { $0.va > m.va } ?? all.count)
                let after = words(), changed = stride(from: 0, to: before.count, by: 4).filter { before[$0..<$0 + 4] != after[$0..<$0 + 4] }.count
                #expect(changed <= 64 + 64 + 1, "\(changed) entries")
            }
            #expect(Self.agree(d, all, probe: all[4000].va))
            for bytes in [1, 2, 3, 4, 5] as [UInt64] { #expect(List.gap(l, bytes: bytes * Self.page, from: Domain.firstMappable, to: Self.top) == Self.gap(all, bytes * Self.page)) }
        }

        /// A domain at its limit: a split is refused and changes nothing; a slot freed anywhere lets it through.
        @Test func aFullListRefusesASplitAndChangesNothing() throws {
            let (arena, _) = DomainTests.world()
            let d = try #require(Domain.create()), o = DomainTests.object(arena, pages: 3)
            var made: UInt64 = 0
            while DomainTests.map(d, o).0 == .ok { made += 1 }
            let va = Domain.firstMappable + 1000 * 3 * Self.page
            #expect(made == 8192 && Domain.unmap(d, va: va + Self.page, pages: 1) == .noMemory && Domain.protect(d, va: va + Self.page, pages: 1, access: .read) == .noMemory)
            #expect(Domain.mappingCount(d) == 8192 && Domain.find(d, va + Self.page)?.mapping.pages == 3)
            #expect(Domain.unmap(d, va: Domain.firstMappable, pages: 3) == .ok && Domain.unmap(d, va: va + Self.page, pages: 1) == .ok)
            #expect(Domain.mappingCount(d) == 8192 && Domain.find(d, va + Self.page) == nil && Domain.find(d, va + 2 * Self.page)?.mapping.offset == 2)
        }

        /// One core maps and unmaps in a full chunk, which so splits and closes again, as the other touches what stays mapped: every touch finds its page.
        @Test func aSplitAndTouchesMeetOnTwoCores() throws {
            let (arena, free) = DomainTests.world()
            let d = try #require(Domain.create()), o = DomainTests.object(arena, pages: 1)
            let kept = List.perChunk
            for i in 0..<kept { #expect(DomainTests.map(d, o, hint: Domain.firstMappable + i * 4 * Self.page).0 == .ok) }
            Cores.touchFreeFrames()
            let lost = Cores.meet + 80, refused = Cores.meet + 88
            Crucible.writeWord(lost, 0); Crucible.writeWord(refused, 0)
            Cores.two { k in
                var round: UInt64 = 0
                while round < 400 {
                    if k == 0 {
                        let at = Domain.firstMappable + (round * 37 % kept * 4 + 1) * Self.page
                        for j in 0..<2 as Range<UInt64> where DomainTests.map(d, o, hint: at + j * Self.page).0 != .ok { Cores.count(refused) }
                        if Domain.unmap(d, va: at, pages: 2) != .ok { Cores.count(refused) }
                    } else {
                        let va = Domain.firstMappable + round * 53 % kept * 4 * Self.page
                        if !Domain.fault(d, va, want: .write) { Cores.count(lost) }
                    }
                    round += 1
                }
            }
            #expect(Cores.read(lost) == 0 && Cores.read(refused) == 0 && Domain.mappingCount(d) == kept)
            MemoryObject.destroy(arena, o.index, generation: Arena.liveGeneration(arena, o.index)!)
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == free && FrameTable.balanced)
        }

        /// A window ends on one core as the other maps ordinary memory around it, in chunks that split: no mapping of the window is left in a domain
        /// that had many, and all the others are.
        @Test func aWindowsEndAndMapsMeetOnTwoCores() throws {
            let d = HardwareTests.setup(authority: Domain.authorityHardware), rec = HardwareTests.rec
            let arena = HardwareTests.arena(.memory), o = DomainTests.object(arena, pages: 1)
            let lease = HardwareTests.call(.lease, 0).r1, base = Domain.firstMappable
            for i in 0..<100 as Range<UInt64> { #expect(DomainTests.map(rec, o, hint: base + i * 8 * Self.page).0 == .ok) }
            Cores.touchFreeFrames()
            var rounds: UInt64 = 0, bad = 0
            while rounds < 60, bad == 0 {
                let w = HardwareTests.call(.lease, 1, lease, 0x40_0000_0000, 4096).r1
                for i in 0..<20 as Range<UInt64> where HardwareTests.call(.vmMap, d, w, 0, 4096, base + (i * 40 + 1) * Self.page, 3).status != .ok { bad += 1 }
                if List.marked(Domain.list(rec)) != 20 { bad += 1 }
                Cores.two { k in
                    if k == 0 { for i in 0..<60 as Range<UInt64> where DomainTests.map(rec, o, hint: base + (i * 13 % 100 * 8 + 3) * Self.page).0 != .ok { Cores.count(Cores.meet + 64) } }
                    else { _ = HardwareTests.call(.lease, 15, w) }
                }
                if List.marked(Domain.list(rec)) != 0 || Domain.mappingCount(rec) != 160 { bad += 1 }
                for i in 0..<100 as Range<UInt64> where Domain.unmap(rec, va: base + (i * 8 + 3) * Self.page, pages: 1) != .ok { bad += 1 }
                _ = HardwareTests.call(.capClose, w)
                rounds += 1
            }
            #expect(bad == 0 && rounds == 60 && Domain.mappingCount(rec) == 100)
        }
    }
}
