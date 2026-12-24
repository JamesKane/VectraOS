// [BM] An endpoint's badge values (core/Badges.swift): the extendible hash holds `limit` values, grows a leaf at a time, keeps a value's
// handles counted and its notice pending until taken, and a crowded leaf stops at its 255 entries.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct BadgesTests {
        /// Adds `v`, giving it a frame whenever it asks for one.
        static func add(_ dir: UInt64, _ v: UInt64) -> Badges.Added {
            var spare: UInt64 = 0
            while true {
                let r = Badges.add(dir, v, spare: &spare)
                guard r == .needFrame else { if spare != 0 { FrameTable.free(spare) }; return r }
                spare = FrameTable.alloc()!
            }
        }

        @Test func theLimitIsHeldAndEveryNoticeIsTakenOnce() throws {
            _ = KernelTests.boot()
            let dir = FrameTable.alloc()!
            let before = FrameTable.freeFrames
            for v in 0..<Badges.limit { #expect(Self.add(dir, v * 3 + 7) == .done) }
            #expect(Badges.held(dir) == Badges.limit && Self.add(dir, 1 << 40) == .full)
            #expect(Self.add(dir, 7) == .done && Badges.handles(dir, 7) == 2)                         // a second handle to a held value is no new value
            #expect(Badges.leafCount(dir) <= Badges.leaves && before - FrameTable.freeFrames == Badges.leafCount(dir))
            #expect(Badges.drop(dir, 7, keep: true) == 1)
            for v in 0..<Badges.limit { #expect(Badges.drop(dir, v * 3 + 7, keep: true) == 0) }
            #expect(Badges.drop(dir, 7, keep: true) == nil && Badges.held(dir) == Badges.limit)        // pending values still hold their entries
            var seen = [Bool](repeating: false, count: Int(Badges.limit))
            while let v = Badges.takePending(dir) { #expect(!seen[Int((v - 7) / 3)]); seen[Int((v - 7) / 3)] = true }
            #expect(seen.allSatisfy { $0 } && Badges.held(dir) == 0)
            Badges.free(dir)
            #expect(FrameTable.freeFrames == before + 1)                                                 // every leaf and the directory
        }

        @Test func aFewValuesTakeOneLeaf() throws {
            _ = KernelTests.boot()
            let dir = FrameTable.alloc()!
            for v in 0..<UInt64(200) { #expect(Self.add(dir, v) == .done) }
            #expect(Badges.leafCount(dir) == 1)
            for v in 0..<UInt64(200) { #expect(Badges.drop(dir, v, keep: false) == 0) }                // an ended endpoint: nothing pends
            #expect(Badges.held(dir) == 0 && Badges.takePending(dir) == nil)
            Badges.free(dir)
        }

        @Test func valuesCrowdingOneLeafStopAtItsEntries() throws {
            _ = KernelTests.boot()
            let dir = FrameTable.alloc()!
            var v: UInt64 = 0, added: UInt64 = 0
            while added < Badges.entries {
                if Badges.slot(v) == 0 { #expect(Self.add(dir, v) == .done); added += 1 }
                v += 1
            }
            while Badges.slot(v) != 0 { v += 1 }
            #expect(Self.add(dir, v) == .full && Badges.held(dir) == Badges.entries)
            while Badges.slot(v) != 31 { v += 1 }
            #expect(Self.add(dir, v) == .done)                                                          // another leaf still takes values
            Badges.free(dir)
        }

        /// Through badge_mint: one endpoint holds far more than 256 sessions (a domain's table, 15,456 handles, is the bound here).
        @Test func anEndpointHoldsAThousandSessions() throws {
            let (d, fs) = KernelTests.boot()
            _ = KernelTests.makeOn0(d, arg: 1)
            Crucible.hostCore = 0; #expect(Kernel.begin(core: 0, frame: fs) == .resume)
            KernelTests.call(fs, .endpointCreate); #expect(Kernel.enter(core: 0, cause: .call, frame: fs) == .resume)
            let ep = Crucible.readWord(fs + 8)
            for v in 0..<UInt64(1000) {
                KernelTests.call(fs, .badgeMint, ep, 0x5e55_0000 + v); #expect(Kernel.enter(core: 0, cause: .call, frame: fs) == .resume)
                #expect(Crucible.readWord(fs) == 0)
            }
        }
    }
}
