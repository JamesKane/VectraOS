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
    /// A frame of the contiguous pool's, just allocated: one referrer.
    static func adopt(_ pa: UInt64) -> UInt32 {
        Crucible.writeWord(FrameTable.recordAddress(pa), one)
        return UInt32(truncatingIfNeeded: pa >> 12)
    }
    static func sharers(_ f: UInt32) -> UInt64 { unsafe NativeWorld.load(word(f), .acquire) >> 32 }
    static func addSharer(_ f: UInt32) { _ = unsafe NativeWorld.fetchAdd(word(f), one, .relaxed) }
    static func dropSharer(_ f: UInt32) -> Bool { unsafe NativeWorld.fetchAdd(word(f), 0 &- one, .acqRel) >> 32 == 1 }
    static func free(_ f: UInt32) { FrameTable.free(pa(f)); Watchdog.step() }       // an object may hold very many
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

/// The world arenas run their slots in: the hardware's atomics, and `scrub`, part 2 of the object itself (lib/object `World.scrub`),
/// which runs once per death after the last pin and before the slot is poisoned, on the core that dropped it. The slot's kind word
/// (set at `format`) says what the object holds. Nothing here may take a lock a pinner can hold: a Memory object gives its index
/// header's reference back, which takes the frame table's alone.
enum CoreWorld: World {
    @inline(__always) static func load(_ a: UnsafeRawPointer, _ o: Order) -> UInt64 { unsafe NativeWorld.load(a, o) }
    @inline(__always) static func store(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) { unsafe NativeWorld.store(a, v, o) }
    @inline(__always) static func fetchAdd(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 { unsafe NativeWorld.fetchAdd(a, v, o) }
    @inline(__always) static func exchange(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 { unsafe NativeWorld.exchange(a, v, o) }
    @inline(__always) static func fetchMax(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 { unsafe NativeWorld.fetchMax(a, v, o) }
    static func lock(_ a: UnsafeMutableRawPointer) { while unsafe NativeWorld.exchange(a, 1, .acquire) != 0 { Crucible.relax() } }
    static func unlock(_ a: UnsafeMutableRawPointer) { unsafe NativeWorld.unlock(a) }
    static func signal(_ doorbell: Int) { unsafe NativeWorld.signal(doorbell) }

    static var kindWord: Int { 48 }
    static func scrub(_ slot: UnsafeMutableRawPointer) {
        let word = unsafe NativeWorld.load(slot + kindWord, .relaxed), kind = word & 0xff              // above it: Arena's hold, and where the slot's bit is
        let data = unsafe NativeWorld.load(slot + SlotWord.data, .relaxed)
        if kind == UInt64(Kind.memory.rawValue) { MemoryObject.release(MemoryObject.header(data)) }
        if kind == UInt64(Kind.thread.rawValue) { Thread.release(data) }
        if kind == UInt64(Kind.endpoint.rawValue) { Ipc.close(data) }
        if kind == UInt64(Kind.signal.rawValue) { Signals.close(data) }
        if kind == UInt64(Kind.doorbell.rawValue) { Doorbells.close(data) }
        if kind == UInt64(Kind.line.rawValue) { Lines.close(data) }
        if kind == UInt64(Kind.stream.rawValue) { Streams.close(data) }
        if kind == UInt64(Kind.waitSet.rawValue) { WaitSets.close(data) }
        if kind == UInt64(Kind.domain.rawValue) { Domain.release(data) }
        if kind == UInt64(Kind.schedContext.rawValue) { SchedContext.release(data) }
        Arena.left(word)
    }
}
