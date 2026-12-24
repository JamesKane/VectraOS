// [BM] FrameTable.allocRun after the free list has been scrambled: a run is found in the records, and the counts stay balanced.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct FrameRunTests {
        @Test func aRunSurvivesAScrambledFreeList() throws {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16)); _ = FrameTable.boot()
            var held: [UInt64] = []
            for _ in 0..<40 { held.append(FrameTable.alloc()!) }
            for i in stride(from: 0, to: 40, by: 3) { FrameTable.free(held[i]) }                // holes in an irregular order
            for i in stride(from: 1, to: 40, by: 3) { FrameTable.free(held[i]) }
            let before = FrameTable.freeFrames
            let run = FrameTable.allocRun(8)!
            #expect(FrameTable.freeFrames == before - 8 && FrameTable.balanced)
            for i in 0..<8 { #expect(FrameTable.state(of: run + UInt64(i) * 4096) == .allocated) }
            for i in 0..<8 { #expect(FrameTable.free(run + UInt64(i) * 4096)) }                  // and each goes back one by one
            #expect(FrameTable.freeFrames == before && FrameTable.balanced)
            #expect(FrameTable.allocRun(1 << 40) == nil)                                           // more than exists: nothing changes
            #expect(FrameTable.freeFrames == before)
        }
    }
}
