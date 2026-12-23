// [BM] The contiguous pool (design 04 §2): one physically contiguous piece of RAM set aside at boot, which only `Contiguous` memory is made of
// (`mem_create` flag bit 4). Long runs cannot be found reliably once memory has been used, and `FrameTable.allocRun` looks for one through every
// record; here a run costs a few steps, whatever the machine's RAM.
//
// A buddy allocator over the pool's own frame records. A free block of 2^k frames, aligned to its size, is on list k; its first frame's record says
// so: order k + 1 in bits 32 to 47 of the second word, the next block in the low half of that word, the one before in the low half of the first. A
// request takes a block and gives back what it does not need, so nothing is lost to rounding. Frames come back one at a time, as the page index drops
// them (`FrameTable.free` sees the pool's mark in the record), and each joins its free neighbours up to the largest block. Each operation is a few
// steps per order under one leaf lock; the work that grows with a run (its records, its zeroing) is done outside it.
//
// The pool's frames count as free while they are here and as allocated while a memory has them, so what leaks from it shows in the same counts.

enum ContiguousPool {
    /// The largest pool: 2^15 frames, 128 MiB. What needs it is a display engine's images (drivers/display/linlon), up to 6 a connection: a 4K one
    /// is a run of 8100 frames, a little under 32 MiB, and two or three are held at once beside the other drivers' runs, less than 8 MiB together.
    /// A machine gives at most 1/32 of its free RAM, as idle pool frames serve nothing else: 128 MiB of 4 GiB, 64 MiB of a little less, 16 MiB of a little over 512 MiB.
    /// One with less than 64 MiB free has none, and one with no free run as large as its share, aligned to its size, the next power of two down.
    static let maxOrder: UInt64 = 15
    static let ramShare: UInt64 = 32, leastFrames: UInt64 = 512
    static let mark: UInt64 = 1 << 56                                 // the record's pool byte
    // Words of the frame table's header page, on cache lines of their own.
    private static let wBase: UInt64 = 472, wFrames: UInt64 = 473, wFree: UInt64 = 474
    static let wHeads: UInt64 = 480, wLock: UInt64 = 496              // the heads, one an order, fill the words up to the lock (a host test holds them to it)

    /// The pool a machine with `free` free frames gets, in frames: a power of two, or 0.
    static func frames(forFree free: UInt64) -> UInt64 {
        var n: UInt64 = 1 << maxOrder
        while n > free / ramShare { n >>= 1 }
        return n >= leastFrames ? n : 0
    }

    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(FrameTable.headerWord(wLock))) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(FrameTable.headerWord(wLock))) }
    private static func word(_ w: UInt64) -> UInt64 { Crucible.readWord(FrameTable.headerWord(w)) }
    private static func put(_ w: UInt64, _ v: UInt64) { Crucible.writeWord(FrameTable.headerWord(w), v) }

    static var base: UInt64 { word(wBase) }
    static var frames: UInt64 { word(wFrames) }
    static var freeFrames: UInt64 { word(wFree) }

    /// Takes over `[base, base + frames)`, whose records FrameTable.boot has written (free, marked, on no list): one block.
    static func boot(base: UInt64, frames: UInt64) {
        put(wBase, base); put(wFrames, frames); put(wFree, frames); put(wLock, 0)
        var k: UInt64 = 0
        while k <= maxOrder { put(wHeads + k, 0); k += 1 }
        if frames != 0 { push(base >> 12, order: UInt64(frames.trailingZeroBitCount)) }
    }

    // MARK: the lists (under the lock)

    private static func record(_ f: UInt64) -> UInt64 { FrameTable.recordAddress(f << 12) }
    private static func freeWord(order: UInt64, next: UInt64) -> UInt64 { mark | (order + 1) << 32 | next }
    private static func push(_ f: UInt64, order k: UInt64) {
        let head = word(wHeads + k), r = record(f)
        Crucible.writeWord(r, 0); Crucible.writeWord(r + 8, freeWord(order: k, next: head))
        if head != 0 { Crucible.writeWord(record(head), f) }
        put(wHeads + k, f)
    }
    /// Takes the block at `f` off list `k`; its record then heads no block.
    private static func remove(_ f: UInt64, order k: UInt64) {
        let r = record(f), prev = Crucible.readWord(r), next = Crucible.readWord(r + 8) & 0xffff_ffff
        if prev == 0 { put(wHeads + k, next) } else { Crucible.writeWord(record(prev) + 8, freeWord(order: k, next: next)) }
        if next != 0 { Crucible.writeWord(record(next), prev) }
        Crucible.writeWord(r, 0); Crucible.writeWord(r + 8, mark)
    }

    // MARK: runs

    /// `n` frames at consecutive addresses, the first a multiple of 2^`alignLog2` bytes, zeroed (K.43); `nil` when no free block holds them.
    static func alloc(_ n: UInt64, alignLog2: UInt64) -> UInt64? {
        guard n > 0, n <= frames, alignLog2 <= 12 + maxOrder else { return nil }
        var order: UInt64 = alignLog2 > 12 ? alignLog2 - 12 : 0
        while 1 << order < n { order += 1 }
        lock()
        var k = order
        while k <= maxOrder, word(wHeads + k) == 0 { k += 1 }
        guard k <= maxOrder else { unlock(); return nil }
        let first = word(wHeads + k)
        remove(first, order: k)
        // What is past the run goes back, as the largest aligned blocks: halves while the run fits the lower one, then the tail of the last.
        var at = first, size: UInt64 = 1 << k, need = n
        while need != size {
            size >>= 1; k -= 1
            if need <= size { push(at + size, order: k) } else { at += size; need -= size }
        }
        put(wFree, word(wFree) - n)
        unlock()
        var i: UInt64 = 0
        while i < n {                                                 // ours: no list names these records, so no other core looks at them
            let r = record(first + i)
            Crucible.writeWord(r, 0); Crucible.writeWord(r + 8, mark | UInt64(FrameState.allocated.rawValue) << 48)
            Crucible.zeroPage((first + i) << 12)
            i += 1
        }
        return first << 12
    }

    /// A pool frame comes back (`FrameTable.free`) and joins its free neighbours. `false` when it was not allocated.
    static func free(_ pa: UInt64) -> Bool {
        lock(); defer { unlock() }
        guard Crucible.readWord(record(pa >> 12) + 8) == mark | UInt64(FrameState.allocated.rawValue) << 48 else { return false }
        let origin = base >> 12, top = UInt64(frames.trailingZeroBitCount)
        var f = pa >> 12, k: UInt64 = 0
        Crucible.writeWord(record(f), 0); Crucible.writeWord(record(f) + 8, mark)
        while k < top {
            let buddy = origin + ((f - origin) ^ (1 << k))
            guard Crucible.readWord(record(buddy) + 8) & ~0xffff_ffff == freeWord(order: k, next: 0) else { break }
            remove(buddy, order: k)
            f = min(f, buddy); k += 1
        }
        push(f, order: k)
        put(wFree, word(wFree) + 1)
        return true
    }
}
