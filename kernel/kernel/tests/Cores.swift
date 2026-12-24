// [BM] Two real host threads standing for two cores, for the checks that the core's shared records survive being used from two cores at
// once. Each check states what must hold however the two interleave; none depends on timing. The two meet before their bodies run (each
// counts itself in and waits for the other), so the bodies overlap. The host Crucible's memory is a dictionary of pages filled on first
// touch, so a check touches every page the two will use before they start (`touchFreeFrames`), and the threads only read the dictionary.
import Dispatch
@testable import AthanorCore

enum Cores {
    /// Host memory below the machine's RAM, which no frame table hands out: where the two meet.
    static let meet: UInt64 = 0x3f00_0000

    /// Runs `body(0)` and `body(1)` at the same time, each on its own host thread; returns when both have.
    static func two(_ body: (Int) -> Void) {
        let m = meet
        Crucible.writeWord(m, 0)
        DispatchQueue.concurrentPerform(iterations: 2) { k in
            count(m)
            while unsafe NativeWorld.load(Crucible.pointer(m), .seqCst) < 2 {}
            body(k)
        }
    }

    /// Counts in a word of host memory (an atomic add: both threads count).
    static func count(_ word: UInt64) { _ = unsafe NativeWorld.fetchAdd(Crucible.pointer(word), 1, .seqCst) }
    /// Reads such a word.
    static func read(_ word: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(word), .seqCst) }

    /// Makes the pages of every frame the frame table has left exist, so threads that allocate frames never add a page.
    static func touchFreeFrames() {
        var held: [UInt64] = []
        while let f = FrameTable.alloc() { Crucible.zeroPage(f); held.append(f) }
        for f in held { FrameTable.free(f) }
    }
}
