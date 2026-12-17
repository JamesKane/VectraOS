// [BM] What lib/memory's page index needs of the kernel's frames (`MemWorld`), made of the frame table: a frame is named by its
// physical address >> 12 (0 is none), its referrer count is the high half of its record's first word (the low half is the
// page-table entries that name it, `mapRefs`), counted with one atomic add each way. The word's address is the record's.

enum CoreFrames: MemWorld {
    static var fanoutBits: Int { 9 }
    private static let one: UInt64 = 1 << 32

    @inline(__always) private static func pa(_ f: UInt32) -> UInt64 { UInt64(f) << 12 }
    fileprivate static func word(_ f: UInt32) -> UnsafeMutableRawPointer { unsafe Crucible.pointer(FrameTable.recordAddress(pa(f))) }

    static func alloc() -> UInt32 {
        guard let p = FrameTable.alloc() else { return 0 }
        Crucible.writeWord(FrameTable.recordAddress(p), one)                      // one referrer
        return UInt32(truncatingIfNeeded: p >> 12)
    }
    static func sharers(_ f: UInt32) -> UInt64 { unsafe NativeWorld.load(word(f), .acquire) >> 32 }
    static func addSharer(_ f: UInt32) { _ = unsafe NativeWorld.fetchAdd(word(f), one, .relaxed) }
    static func dropSharer(_ f: UInt32) -> Bool { unsafe NativeWorld.fetchAdd(word(f), 0 &- one, .acqRel) >> 32 == 1 }
    static func free(_ f: UInt32) { FrameTable.free(pa(f)) }
    static func load(_ f: UInt32, _ word: Int) -> UInt64 { Crucible.readWord(pa(f) + UInt64(word) * 8) }
    static func store(_ f: UInt32, _ word: Int, _ value: UInt64) { Crucible.writeWord(pa(f) + UInt64(word) * 8, value) }
    static func copy(_ to: UInt32, _ from: UInt32) {
        var i: UInt64 = 0
        while i < 512 { Crucible.writeWord(pa(to) + i * 8, Crucible.readWord(pa(from) + i * 8)); i += 1 }
    }
}

typealias CorePages = Pages<CoreFrames, SoundIndex>

extension CoreFrames {
    /// How many page-table entries name the frame: the low half of its record's first word.
    static func mapRefs(_ f: UInt32) -> UInt64 { unsafe NativeWorld.load(word(f), .acquire) & 0xffff_ffff }
    static func addMapRef(_ f: UInt32) { _ = unsafe NativeWorld.fetchAdd(word(f), 1, .relaxed) }
    static func dropMapRef(_ f: UInt32) { _ = unsafe NativeWorld.fetchAdd(word(f), ~0, .acqRel) }
}
