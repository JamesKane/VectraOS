// [BM] A domain's capability table in chunks (01 §2 A.2, K.1): its root frame first, a frame taken singly each time the table fills a
// chunk, up to 1022 handles; handles in later chunks behave as any other; every chunk goes back; a domain is made with no run of free
// frames; and two cores installing across a chunk's edge add it once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct CapChunkTests {
        /// A frame table over `freeMiB` of RAM, an arena of objects in one of its frames, and one live object.
        static func world(freeMiB: UInt64 = 8) -> (arena: UInt64, index: UInt64, generation: UInt64) {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: freeMiB)); _ = FrameTable.boot()
            let arena = FrameTable.alloc()!
            _ = Arena.format(at: arena, bytes: 4096, kind: .doorbell)
            let o = Arena.allocate(arena, data: 7)!
            return (arena, o.index, o.generation)
        }
        static func install(_ table: UInt64, _ o: (arena: UInt64, index: UInt64, generation: UInt64)) -> Handle? {
            CapTable.install(table, kind: .endpoint, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits))
        }
        /// The chunks a table holding `n` slots needs: the root's 124, then 128 each.
        static func chunks(_ n: UInt64) -> UInt64 { n <= 124 ? 1 : 1 + (n - 124 + 127) / 128 }

        @Test func aTableGrowsAChunkAtATimeToItsLimitAndNoFurther() throws {
            let o = Self.world()
            let root = try #require(FrameTable.alloc())
            CapTable.format(root: root)
            let free0 = FrameTable.freeFrames
            var handles: [Handle] = []
            while let h = Self.install(root, o) {
                handles.append(h)
                if UInt64(handles.count) == 124 || UInt64(handles.count) == 125 { #expect(free0 - FrameTable.freeFrames == Self.chunks(UInt64(handles.count)) - 1) }
            }
            #expect(UInt64(handles.count) == CapTable.limit && CapTable.limit == 1022)
            #expect(free0 - FrameTable.freeFrames == CapTable.maxChunks - 1)                                     // eight frames beside the root, each taken singly
            #expect(Self.install(root, o) == nil)                                                                // full: refused, and nothing taken
            #expect(free0 - FrameTable.freeFrames == CapTable.maxChunks - 1)
            for h in [handles[0], handles[123], handles[124], handles[500], handles[1021]] {                    // every chunk's handles resolve
                guard case .entry(let e) = CapTable.find(root, h, kind: .endpoint, need: .inspect) else { Issue.record("slot \(h.slot)"); continue }
                #expect(e.index == o.index && e.objectGeneration == o.generation)
            }
            let late = handles[900]
            #expect(CapTable.attenuate(root, late, keep: .inspect) == .ok)
            #expect(CapTable.info(root, late).2.bits == Rights.inspect.bits)
            guard case .status(let s) = CapTable.find(root, late, kind: .endpoint, need: .grant) else { Issue.record("grant kept"); return }
            #expect(s == .noRights)
            #expect(CapTable.close(root, late) == .ok && CapTable.used(root) == 1021)
            #expect(CapTable.info(root, late).0 == .revoked)                                                     // its slot moved on
            let again = try #require(Self.install(root, o))                                                     // the freed slot is reused, in its chunk
            #expect(again.slot == late.slot && again.generation == late.generation + 1)
            CapTable.releaseChunks(root)
            #expect(FrameTable.freeFrames == free0 && FrameTable.balanced)
        }

        @Test func withNoFrameForAChunkATableAnswersAsFull() throws {
            let o = Self.world()
            let allocated0 = FrameTable.allocatedFrames
            let root = try #require(FrameTable.alloc())
            CapTable.format(root: root)
            for _ in 0..<124 { _ = try #require(Self.install(root, o)) }                                       // the root is full
            var held: [UInt64] = []
            while let f = FrameTable.alloc() { held.append(f) }
            #expect(Self.install(root, o) == nil && CapTable.used(root) == 124 && CapTable.bumped(root) == 124) // as a full table: nothing changed
            FrameTable.free(held.removeLast())
            let h = try #require(Self.install(root, o))                                                         // the frame becomes the next chunk
            #expect(h.slot == 124 && FrameTable.freeFrames == 0)
            for f in held { FrameTable.free(f) }
            CapTable.releaseChunks(root)
            FrameTable.free(root)
            #expect(FrameTable.balanced && FrameTable.allocatedFrames == allocated0)
        }

        @Test func aDomainWithAGrownTableGivesEveryFrameBack() throws {
            let o = Self.world()
            let free0 = FrameTable.freeFrames
            let d = try #require(Domain.create())
            let table = Domain.capTable(d)
            for _ in 0..<600 { _ = try #require(Self.install(table, o)) }
            #expect(CapTable.chunk(table, Self.chunks(600) - 1) != 0 && CapTable.chunk(table, Self.chunks(600)) == 0)
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == free0 && FrameTable.balanced)
        }

        /// Every other frame held: no two free frames are adjacent, so no run of two exists, and a domain is still made and its table grown.
        @Test func aDomainIsMadeWithOnlyScatteredFramesFree() throws {
            let o = Self.world()
            var held: [UInt64] = []
            while let f = FrameTable.alloc() { held.append(f) }
            held.sort()
            var kept: [UInt64] = []
            for (i, f) in held.enumerated() { if i % 2 == 0 { FrameTable.free(f) } else { kept.append(f) } }
            #expect(FrameTable.allocRun(2) == nil)                                                              // fragmented: no run left
            let free0 = FrameTable.freeFrames
            let d = try #require(Domain.create())
            let table = Domain.capTable(d)
            var n: UInt64 = 0
            while Self.install(table, o) != nil { n += 1 }
            #expect(n == CapTable.limit)
            Domain.destroy(d)
            #expect(FrameTable.freeFrames == free0)
            for f in kept { FrameTable.free(f) }
            #expect(FrameTable.balanced)
        }

        /// Two cores install at once into a table two slots short of a chunk's edge: the chunk is added once (the loser's frame goes back),
        /// every handle names its own slot, and no frame is lost. Repeated so the two meet at the edge many times.
        @Test func twoCoresInstallingAcrossAChunksEdgeAddItOnce() throws {
            let o = Self.world()
            Cores.touchFreeFrames()
            let errors: UInt64 = 0x3f00_1000
            Crucible.writeWord(errors, 0)
            let free0 = FrameTable.freeFrames
            var round = 0
            while round < 300 {
                let root = try #require(FrameTable.alloc())
                CapTable.format(root: root)
                for _ in 0..<122 { _ = try #require(Self.install(root, o)) }
                let got: UInt64 = 0x3f00_2000                                                                   // each core's handles, 4 words apiece
                Crucible.writeWord(got, 0)                                                                         // its page exists before the threads use it
                Cores.two { k in
                    var n: UInt64 = 0
                    while n < 4 {
                        if let h = Self.install(root, o) { Crucible.writeWord(got + (UInt64(k) * 4 + n) * 8, h.raw) } else { Cores.count(errors) }
                        n += 1
                    }
                }
                var slots: [UInt64] = []
                for w in 0..<8 as Range<UInt64> {
                    let h = Handle(raw: Crucible.readWord(got + w * 8))
                    if case .entry(let e) = CapTable.find(root, h, kind: .endpoint, need: .grant), e.index == o.index {} else { Cores.count(errors) }
                    slots.append(h.slot)
                }
                #expect(Set(slots).count == 8 && slots.allSatisfy { $0 >= 122 && $0 < 130 })
                #expect(CapTable.used(root) == 130 && free0 - FrameTable.freeFrames == 2)                         // the root and one chunk
                CapTable.releaseChunks(root)
                FrameTable.free(root)
                round += 1
            }
            #expect(Crucible.readWord(errors) == 0 && FrameTable.freeFrames == free0 && FrameTable.balanced)
        }
    }
}
