// [BM] The Crucible's surface, as the core uses it (Athanor design 07 §1, §2; K.46). The core holds no architecture type
// and imports no C: everything the machine must say or do comes through `Crucible`, the one enum each build has (the
// arm64 one in crucible/arm64, the development host's in crucible/host). The protocol is made only of static requirements:
// it costs nothing at run time, and a member a new architecture forgets is a compile error, not a link error.
//
// Only what the core uses today is here. A group of 07 §2 joins when code needs it (Translation and TLB with the memory
// manager, Time and Interrupts with the scheduler); each addition lands with its use, in every Crucible.

protocol CrucibleSurface {
    /// Where RAM starts: the build's (the board's RAM below 4 GiB is firmware's).
    static var ramBase: UInt64 { get }
    /// One aligned 64-bit word of memory the kernel can read: the loader's handoff, a range table, bootfs.
    static func readWord(_ address: UInt64) -> UInt64
}
