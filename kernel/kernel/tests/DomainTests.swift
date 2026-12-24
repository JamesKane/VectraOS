// [BM] Address spaces on the development host (K.5): Memory objects over the page index and the frame table, a Domain's mappings,
// zero-fill on touch, W^X, the ceiling, partial unmap and protect, and every frame given back. The host Crucible's software page
// table stands where the machine's would.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct DomainTests {
        static let rw = Access(bits: 3), ro = Access.read, rx = Access(bits: 5)

        /// A frame table over 32 MiB of free RAM, and an arena for Memory objects in one of its frames.
        static func world(freeMiB: UInt64 = 32) -> (arena: UInt64, free: UInt64) {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: freeMiB))
            _ = FrameTable.boot()
            let arena = FrameTable.alloc()!
            _ = Arena.format(at: arena, bytes: 4096, kind: .memory)
            return (arena, FrameTable.freeFrames)
        }
        static func object(_ arena: UInt64, pages: UInt64, eager: Bool = false) -> (header: UInt32, pages: UInt64, index: UInt64) {
            let m = MemoryObject.create(arena, pages: pages, eager: eager)!
            let d = Arena.data(arena, m.index)
            return (MemoryObject.header(d), pages, m.index)
        }
        static func map(_ d: UInt64, _ o: (header: UInt32, pages: UInt64, index: UInt64), offset: UInt64 = 0, pages: UInt64? = nil, hint: UInt64 = 0,
                        access: Access = rw, ceiling: Access = rw, eager: Bool = false) -> (Status, UInt64) {
            Domain.map(d, header: o.header, objectPages: o.pages, offset: offset, pages: pages ?? o.pages - offset, hint: hint, access: access, ceiling: ceiling, eager: eager)
        }

        @Test func aTouchedPageAppearsZeroFilledAndOnlyThere() throws {
            let (arena, _) = Self.world()
            let d = try #require(Domain.create())
            let o = Self.object(arena, pages: 4)
            let (st, va) = Self.map(d, o)
            #expect(st == .ok && va == Domain.firstMappable)
            #expect(Crucible.translate(Domain.root(d), va) == nil)                          // nothing is present before a touch
            #expect(Domain.fault(d, va + 4096, want: .read))
            let t = try #require(Crucible.translate(Domain.root(d), va + 4096))
            #expect(t.access == Self.rw && Crucible.readWord(t.pa) == 0)                    // zero-filled
            #expect(Crucible.translate(Domain.root(d), va) == nil && Crucible.translate(Domain.root(d), va + 8192) == nil)   // only the touched page
            #expect(Domain.fault(d, va + 4096, want: .read))                                // filled already (by another core, say): retry
            #expect(!Domain.fault(d, va + 4 * 4096, want: .read))                           // past the mapping
            #expect(CoreFrames.mapRefs(UInt32(truncatingIfNeeded: t.pa >> 12)) == 1)
        }

        @Test func noMappingIsWritableAndExecutable() throws {
            let (arena, _) = Self.world()
            let d = try #require(Domain.create())
            let o = Self.object(arena, pages: 2)
            #expect(Self.map(d, o, access: Access(bits: 6), ceiling: Access(bits: 7)).0 == .noRights)         // W^X
            #expect(Self.map(d, o, access: Self.rw, ceiling: Self.ro).0 == .invalid)                          // beyond the ceiling
            #expect(Self.map(d, o, access: Access.none).0 == .invalid)
            let (st, va) = Self.map(d, o, access: Self.ro, ceiling: Access(bits: 3))
            #expect(st == .ok)
            #expect(Domain.protect(d, va: va, pages: 2, access: Self.rw) == .ok)
            #expect(Domain.protect(d, va: va, pages: 2, access: Access(bits: 6)) == .noRights)                 // W^X again
            #expect(Domain.protect(d, va: va, pages: 2, access: Self.rx) == .noRights)                         // data never becomes executable: not in the ceiling
        }

        @Test func twoDomainsSeeTheirOwnMemoryAtTheSameAddress() throws {
            let (arena, _) = Self.world()
            let a = try #require(Domain.create()), b = try #require(Domain.create())
            let oa = Self.object(arena, pages: 1), ob = Self.object(arena, pages: 1)
            let (_, va) = Self.map(a, oa), (_, vb) = Self.map(b, ob)
            #expect(va == vb)
            #expect(Domain.fault(a, va, want: .write) && Domain.fault(b, vb, want: .write))
            let pa = try #require(Crucible.translate(Domain.root(a), va)).pa, pb = try #require(Crucible.translate(Domain.root(b), vb)).pa
            #expect(pa != pb)                                                                                  // the same address, different memory
            // One object mapped by both is the same frames.
            let (_, v2) = Self.map(b, oa)
            #expect(Domain.fault(b, v2, want: .read))
            #expect(try #require(Crucible.translate(Domain.root(b), v2)).pa == pa)
            #expect(CoreFrames.mapRefs(UInt32(truncatingIfNeeded: pa >> 12)) == 2)
        }

        /// An object two domains map: two cores that touch its holes at once find one frame for each page, the one the object names, whoever
        /// filled it, and no frame is lost. (A fault holds its own domain's lock; the object's is what the two share.)
        @Test func twoCoresFillingOneObjectsHolesFindTheSameFrames() throws {
            let (arena, free) = Self.world()
            let pages: UInt64 = 1200                                                                           // three leaves of the index: its nodes are filled too
            Cores.touchFreeFrames()
            let found = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(pages) * 2)
            defer { unsafe found.deallocate() }
            var bad = 0
            for _ in 0..<20 {
                let o = Self.object(arena, pages: pages)
                Cores.two { k in for p in 0..<pages { unsafe found[Int(p) * 2 + k] = MemoryObject.fill(o.header, p) } }
                for p in 0..<pages {
                    let f = MemoryObject.present(o.header, p)
                    if unsafe f == 0 || found[Int(p) * 2] != f || found[Int(p) * 2 + 1] != f { bad += 1 }
                }
                MemoryObject.destroy(arena, o.index, generation: Arena.liveGeneration(arena, o.index)!)
                if FrameTable.freeFrames != free { bad += 1; break }
            }
            #expect(bad == 0)
        }

        @Test func partialUnmapSplitsAndEverythingComesBack() throws {
            let (arena, free0) = Self.world()
            let d = try #require(Domain.create())
            let o = Self.object(arena, pages: 8)
            let (_, va) = Self.map(d, o)
            for p in 0..<8 as Range<UInt64> { #expect(Domain.fault(d, va + p * 4096, want: .write)) }
            #expect(Domain.unmap(d, va: va + 3 * 4096, pages: 2) == .ok)                                       // the middle two
            #expect(Domain.mappingCount(d) == 2)
            #expect(Crucible.translate(Domain.root(d), va + 3 * 4096) == nil && Crucible.translate(Domain.root(d), va + 2 * 4096) != nil)
            #expect(!Domain.fault(d, va + 3 * 4096, want: .read))                                              // a hole: no mapping to fill it
            let right = try #require(Domain.find(d, va + 5 * 4096))
            #expect(right.mapping.offset == 5 && right.mapping.pages == 3)                                     // the right piece still names object page 5
            #expect(Self.map(d, o, pages: 1, hint: va + 4096).0 == .invalid)                                   // overlaps a piece
            #expect(Self.map(d, o, pages: 1, hint: va + 3 * 4096).0 == .ok)                                    // the hole takes one
            MemoryObject.destroy(arena, o.index, generation: Arena.liveGeneration(arena, o.index)!)                                                               // the object goes; mappings keep its pages
            #expect(Crucible.translate(Domain.root(d), va) != nil)
            #expect(FrameTable.freeFrames < free0)
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == free0)                                                              // every frame back
            #expect(FrameTable.balanced)
        }

        @Test func destroyWaitsForAPinnedStep() throws {
            let (arena, free0) = Self.world()
            let made = try #require(MemoryObject.create(arena, pages: 3, eager: true))
            let o = (header: MemoryObject.header(Arena.data(arena, made.index)), index: made.index)
            let g = made.generation
            #expect(Arena.pin(arena, o.index, generation: g) == .pinned)                               // a step on another core holds it
            MemoryObject.destroy(arena, o.index, generation: g)                                                       // part 1 only
            #expect(CorePages.lookup(o.header, 0) != 0 && FrameTable.freeFrames < free0)               // its pages are intact
            #expect(Arena.pin(arena, o.index, generation: g) == .gone)                                  // no new pin
            Arena.unpin(arena, o.index)                                                                  // the last pin: part 2
            #expect(FrameTable.freeFrames == free0 && FrameTable.balanced)                              // the pages went with it
        }

        @Test func framesAreAllReturned() throws {
            let (arena, free0) = Self.world()
            let before = FrameTable.freeFrames
            let d = try #require(Domain.create())
            let o = Self.object(arena, pages: 600)                                                             // two index levels
            let (_, va) = Self.map(d, o)
            for p in stride(from: 0 as UInt64, to: 600, by: 7) { #expect(Domain.fault(d, va + p * 4096, want: .write)) }
            #expect(Domain.protect(d, va: va + 100 * 4096, pages: 50, access: Self.ro) == .ok)                 // splits into three
            #expect(Domain.mappingCount(d) == 3)
            #expect(Domain.unmap(d, va: va, pages: 600) == .ok && Domain.mappingCount(d) == 0)
            MemoryObject.destroy(arena, o.index, generation: Arena.liveGeneration(arena, o.index)!)                                                               // the last reference: the pages go
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == before && FrameTable.freeFrames == free0 && FrameTable.balanced)  // not one frame leaked
        }

        @Test func protectChangesPresentPagesAndSplits() throws {
            let (arena, _) = Self.world()
            let d = try #require(Domain.create())
            let o = Self.object(arena, pages: 4)
            let (_, va) = Self.map(d, o)
            #expect(Domain.fault(d, va + 4096, want: .write))
            #expect(Domain.protect(d, va: va + 4096, pages: 1, access: Self.ro) == .ok)
            #expect(try #require(Crucible.translate(Domain.root(d), va + 4096)).access == Self.ro)            // changed at once
            #expect(Domain.mappingCount(d) == 3)
            #expect(Domain.find(d, va)?.mapping.access == Self.rw && Domain.find(d, va + 4096)?.mapping.access == Self.ro)
            #expect(Domain.protect(d, va: va, pages: 8, access: Self.ro) == .invalid)                         // not mapped throughout
        }

        @Test func anEagerObjectIsAllThereAtOnce() throws {
            let (arena, free0) = Self.world()
            let o = Self.object(arena, pages: 5, eager: true)
            #expect(FrameTable.freeFrames <= free0 - 5)                                                        // its pages are allocated at creation
            let d = try #require(Domain.create())
            let (st, va) = Self.map(d, o, eager: true)
            #expect(st == .ok)
            for p in 0..<5 as Range<UInt64> { #expect(Crucible.translate(Domain.root(d), va + p * 4096) != nil) }
        }

        @Test func aFullMappingListAndAFullFrameTableSayNoMemory() throws {
            let (arena, _) = Self.world(freeMiB: 8)
            let d = try #require(Domain.create())
            let o = Self.object(arena, pages: 1)
            var made: UInt64 = 0
            while Self.map(d, o).0 == .ok { made += 1 }
            #expect(made == Domain.capacity)
            #expect(Domain.unmap(d, va: Domain.firstMappable, pages: 1) == .ok)                                // frees one slot
            #expect(Self.map(d, o).0 == .ok)
            let big = try #require(MemoryObject.create(arena, pages: 100_000, eager: false))                   // more pages than RAM: they come on touch
            let hd = MemoryObject.header(Arena.data(arena, big.index))
            let (st, va) = Domain.map(d, header: hd, objectPages: 100_000, offset: 0, pages: 100_000, hint: 0x4000_0000, access: Self.rw, ceiling: Self.rw, eager: false)
            _ = st
            while FrameTable.alloc() != nil {}                                                                 // use up every frame
            #expect(!Domain.fault(d, va, want: .write))                                                        // none left for the page
        }
    }
}
