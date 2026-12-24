// [BM] The frame table (Athanor design 04 §2, 07 §4): one 16-byte record per 4 KiB frame of the RAM the loader left to the
// kernel, built at boot from the handoff's range table, sized by that RAM and nothing else. Holes take no records.
// Free ranges (type 1) and bootfs's (type 11, kept reserved: userboot maps it) have records; the kernel's own (type 9)
// and every other range have none. The table sits at the start of the largest free range, its own frames reserved.
//
// The record is lib/memory's `Frame` (S7 measured it); a frame is named by its physical address, and a free one's links are the next free
// frame's number (address >> 12; frame 0 means none, so RAM at address 0 is never handed out), in its second word, and the one before it in
// its first, so that a frame leaves the list from anywhere in a step (`take`).
// This is the single-core form: a free stack, no lock. The per-core magazines and the allocator lock come with the
// scheduler (design 07 §5.2); the sharer and mapping counts come with the memory objects that own them.
// Tests: kernel/tests/FrameTableTests.swift. K.43: `alloc` zeroes the frame before it returns it.

enum FrameTable {
    static let pageBytes: UInt64 = 4096
    static let recordBytes: UInt64 = 16
    static let maxRanges: UInt64 = 64
    static let magic: UInt64 = 0x4652_4d54_424c_0001

    // The header page, which is the first page of the table's own memory.
    private static let wMagic: UInt64 = 0, wFreeHead: UInt64 = 1, wFree: UInt64 = 2, wAllocated: UInt64 = 3
    private static let wReserved: UInt64 = 4, wTotal: UInt64 = 5, wRanges: UInt64 = 6, wRecordBytes: UInt64 = 7
    private static let firstRange: UInt64 = 8       // then 3 words a range: first frame address, frame count, records address
    private static let wShort: UInt64 = 200, wShortAt: UInt64 = 201      // `alloc` found none since `shortage` was last asked; when that last was (ns)
    static let clockLock: UInt64 = 202                                    // SupportPage's lock of the UTC words
    // Words 472 to 503 are the contiguous pool's (ContiguousPool.swift).
    private static let wLock: UInt64 = 504         // the free list's lock, alone on its cache line: a leaf lock (07 section 5.2)

    nonisolated(unsafe) private static var header: UInt64 = 0

    /// The address of word `w` of the header page (ContiguousPool's words are there too).
    static func headerWord(_ w: UInt64) -> UInt64 { unsafe header + w * 8 }
    private static func hword(_ w: UInt64) -> UInt64 { Crucible.readWord(unsafe header + w * 8) }
    private static func put(_ w: UInt64, _ v: UInt64) { Crucible.writeWord(unsafe header + w * 8, v) }
    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(unsafe header + wLock * 8)) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(unsafe header + wLock * 8)) }
    @inline(__always) private static func up(_ x: UInt64) -> UInt64 { (x + pageBytes - 1) & ~(pageBytes - 1) }

    /// What boot did: the table's address and size, for the memory manager to reserve and for a report.
    struct Booted {
        var tableAddress: UInt64
        var tableBytes: UInt64
        var recordBytes: UInt64      // the records alone (the header page is the rest)
        var frames: UInt64
        var free: UInt64             // the contiguous pool's frames among them
    }

    /// The part of a range the kernel can use: its whole pages, once the Crucible has mapped them.
    private static func usable(_ base: UInt64, _ size: UInt64, isBootfs: Bool) -> (UInt64, UInt64)? {
        let start = up(max(base, pageBytes)), end = (base + size) & ~(pageBytes - 1)      // page 0 is never offered: frame 0 means "none" in the free list
        guard end > start, Crucible.mapDirect(start, end - start, writable: !isBootfs) else { return nil }
        return (start, end)
    }

    /// Maps every range that gets records. The boot core, before any other core runs: a mapping that changes is changed while nothing else
    /// has it (DirectMap.swift). `boot` asks for the same ranges again and finds them mapped.
    static func mapRanges() {
        guard Handoff.isPresent else { return }
        var i: UInt64 = 0
        while i < Handoff.rangeCount {
            let r = Handoff.range(i)
            if r.type == Handoff.rangeFree || r.type == Handoff.rangeBootfs { _ = usable(r.base, r.size, isBootfs: r.type == Handoff.rangeBootfs) }
            i += 1
        }
    }

    /// The pages of handoff range `i` that should have records and have none: 0 for a range that is neither free nor bootfs's. Page 0 is not
    /// one of them. After `boot`; the boot reports each (HandoffReport.swift), so RAM the kernel does not use is not left out in silence.
    static func leftOut(_ i: UInt64) -> UInt64 {
        let r = Handoff.range(i)
        guard r.type == Handoff.rangeFree || r.type == Handoff.rangeBootfs else { return 0 }
        let start = up(max(r.base, pageBytes)), end = (r.base + r.size) & ~(pageBytes - 1)
        guard end > start else { return 0 }
        var held: UInt64 = 0, n: UInt64 = 0
        while unsafe header != 0, n < hword(wRanges) {
            let w = firstRange + n * 3, a = max(start, hword(w)), b = min(end, hword(w) + hword(w + 1) * pageBytes)
            if b > a { held += (b - a) / pageBytes }
            n += 1
        }
        return (end - start) / pageBytes - held
    }

    // MARK: boot

    /// Builds the table from the handoff's range table. `nil` without a handoff, with no free range big enough to hold the
    /// table, or with more ranges than the header holds. `pool`: the contiguous pool's frames (a power of two, or 0); as many as the RAM allows
    /// when not given, and fewer when no free range holds that many aligned.
    static func boot(pool wanted: UInt64? = nil) -> Booted? {
        guard Handoff.isPresent else { return nil }
        // Pass 1: the ranges that get records, page aligned, and the largest free one.
        var ranges: UInt64 = 0, frames: UInt64 = 0, records: UInt64 = 0
        var bestSize: UInt64 = 0, bestBase: UInt64 = 0
        var i: UInt64 = 0
        while i < Handoff.rangeCount {
            let r = Handoff.range(i)
            i += 1
            guard r.type == Handoff.rangeFree || r.type == Handoff.rangeBootfs else { continue }
            guard let (start, end) = usable(r.base, r.size, isBootfs: r.type == Handoff.rangeBootfs) else { continue }
            ranges += 1
            frames += (end - start) / pageBytes
            records += up((end - start) / pageBytes * recordBytes)
            if r.type == Handoff.rangeFree && end - start > bestSize { bestSize = end - start; bestBase = start }
        }
        guard ranges > 0, ranges <= maxRanges, frames > 0 else { return nil }
        let bytes = pageBytes + records
        guard bestSize >= bytes else { return nil }
        let table = bestBase
        unsafe header = table
        put(wMagic, magic); put(wRanges, ranges); put(wTotal, frames); put(wRecordBytes, records)
        put(wFree, 0); put(wAllocated, 0); put(wReserved, 0); put(wFreeHead, 0)
        put(wShort, 0); put(wShortAt, 0); put(clockLock, 0)
        put(wLock, 0)                                   // the table may sit in low RAM the firmware left dirty: nothing here is zero until it is written

        // Pass 2: the range index, then every record. Records are written in address order; the free stack is built in
        // reverse (highest first) so the lowest frame is handed out first.
        var n: UInt64 = 0, at = table + pageBytes
        i = 0
        while i < Handoff.rangeCount {
            let r = Handoff.range(i)
            i += 1
            guard r.type == Handoff.rangeFree || r.type == Handoff.rangeBootfs else { continue }
            guard let (start, end) = usable(r.base, r.size, isBootfs: r.type == Handoff.rangeBootfs) else { continue }
            let count = (end - start) / pageBytes
            let w = firstRange + n * 3
            put(w, start); put(w + 1, count)
            put(w + 2, at | (r.type == Handoff.rangeBootfs ? 1 : 0))   // the records' address is page aligned: bit 0 says bootfs
            at += up(count * recordBytes)
            n += 1
        }
        // The contiguous pool: aligned to its size, and the lowest such place, which leaves the most devices able to address it.
        var pool = wanted ?? ContiguousPool.frames(forFree: frames), poolBase: UInt64 = 0
        while pool > 0, poolBase == 0 {
            let size = pool * pageBytes
            var j: UInt64 = 0
            while j < ranges, poolBase == 0 {
                let w = firstRange + j * 3, end = hword(w) + hword(w + 1) * pageBytes
                var at = (hword(w) + size - 1) & ~(size - 1)
                if at < table + bytes, at + size > table { at = (table + bytes + size - 1) & ~(size - 1) }          // past the table itself
                if hword(w + 2) & 1 == 0, at + size <= end { poolBase = at }
                j += 1
            }
            if poolBase == 0 { pool >>= 1 }
        }
        let poolEnd = poolBase + pool * pageBytes
        var reserved: UInt64 = 0, free: UInt64 = 0, head: UInt64 = 0, headRecord: UInt64 = 0
        var k = ranges
        while k > 0 {
            k -= 1
            let w = firstRange + k * 3
            let start = hword(w), count = hword(w + 1), tag = hword(w + 2)
            let records = tag & ~1, isBootfs = tag & 1 != 0
            var f = count
            while f > 0 {
                f -= 1
                let pa = start + f * pageBytes
                let a = records + f * recordBytes
                let inTable = pa >= table && pa < table + bytes
                if isBootfs || inTable {
                    Crucible.writeWord(a, 0); Crucible.writeWord(a + 8, UInt64(FrameState.reserved.rawValue) << 48)
                    reserved += 1
                } else if pa >= poolBase, pa < poolEnd {
                    Crucible.writeWord(a, 0); Crucible.writeWord(a + 8, ContiguousPool.mark)
                } else {
                    Crucible.writeWord(a, 0); Crucible.writeWord(a + 8, (head & 0xffff_ffff) | UInt64(FrameState.free.rawValue) << 48)
                    if headRecord != 0 { Crucible.writeWord(headRecord, pa >> 12) }
                    head = pa >> 12; headRecord = a; free += 1
                }
            }
        }
        put(wFreeHead, head); put(wFree, free); put(wReserved, reserved)
        ContiguousPool.boot(base: poolBase, frames: pool)
        return Booted(tableAddress: table, tableBytes: bytes, recordBytes: records, frames: frames, free: free + pool)
    }

    // MARK: lookup

    /// The record of the frame at `pa`, or 0 when no range holds it (a hole, the kernel's, unaligned).
    static func recordAddress(_ pa: UInt64) -> UInt64 {
        guard unsafe header != 0, pa & (pageBytes - 1) == 0 else { return 0 }
        var lo: UInt64 = 0, hi = hword(wRanges)         // the ranges are sorted: binary search
        while lo < hi {
            let mid = (lo + hi) / 2
            let w = firstRange + mid * 3
            let start = hword(w), count = hword(w + 1)
            if pa < start { hi = mid }
            else if pa >= start + count * pageBytes { lo = mid + 1 }
            else { return (hword(w + 2) & ~1) + (pa - start) / pageBytes * recordBytes }
        }
        return 0
    }

    static func state(of pa: UInt64) -> FrameState? {
        let a = recordAddress(pa)
        guard a != 0 else { return nil }
        return FrameState(rawValue: UInt8(truncatingIfNeeded: Crucible.readWord(a + 8) >> 48))
    }

    // MARK: allocation

    /// The next free frame, zeroed (K.43), or `nil` when none is left.
    static func alloc() -> UInt64? {
        lock()
        let head = hword(wFreeHead)
        guard head != 0 else { put(wShort, 1); unlock(); return nil }
        let pa = head << 12
        let a = recordAddress(pa)
        let next = Crucible.readWord(a + 8) & 0xffff_ffff
        put(wFreeHead, next); put(wFree, hword(wFree) - 1); put(wAllocated, hword(wAllocated) + 1)
        if next != 0 { Crucible.writeWord(recordAddress(next << 12), 0) }
        Crucible.writeWord(a, 0); Crucible.writeWord(a + 8, UInt64(FrameState.allocated.rawValue) << 48)
        unlock()
        Crucible.zeroPage(pa)                               // outside the lock: the frame is ours
        return pa
    }

    /// A shortage: `alloc` finds no frame, and does again before `spell` nanoseconds have gone by without.
    static let spell: UInt64 = 10_000_000_000
    /// Whether a shortage has begun that nobody has been told of. Asked, at `now`, where a call or a fault came to nothing for want of memory.
    static func shortage(now: UInt64) -> Bool {
        lock(); defer { unlock() }
        guard hword(wShort) != 0 else { return false }
        let last = hword(wShortAt)
        put(wShort, 0); put(wShortAt, max(now, 1))
        return last == 0 || now >= last &+ spell
    }

    /// `n` frames at consecutive addresses, zeroed (an arena is reached by arithmetic, so it needs them): a run of free frames is found in the
    /// records and taken out of the free list, its first frame a multiple of `align` frames (a power of two). `nil` when no run is left. It walks
    /// the table under the lock: for boot, not for a hot path.
    static func allocRun(_ n: UInt64, below limit: UInt64 = ~0, above floor: UInt64 = 0, align: UInt64 = 1) -> UInt64? {
        guard n > 0, align > 0, align & (align - 1) == 0 else { return nil }
        lock()
        var lo: UInt64 = 0
        var r: UInt64 = 0
        search: while r < hword(wRanges) {
            let w = firstRange + r * 3
            let start = hword(w), count = hword(w + 1), records = hword(w + 2) & ~1
            var run: UInt64 = 0, i: UInt64 = 0
            while i < count {
                if Crucible.readWord(records + i * recordBytes + 8) >> 48 == UInt64(FrameState.free.rawValue) { run += 1 } else { run = 0 }
                if run >= n {
                    let first = start + (i + 1 - n) * pageBytes
                    if first + n * pageBytes > limit { i = count } else if first >= floor, (first >> 12) & (align - 1) == 0 { lo = first; break search }
                }
                i += 1
            }
            r += 1
        }
        guard lo != 0 else { unlock(); return nil }
        var removed: UInt64 = 0
        while removed < n { unlink(recordAddress(lo + removed * pageBytes)); removed += 1 }
        put(wFree, hword(wFree) - removed); put(wAllocated, hword(wAllocated) + removed)
        unlock()
        var i: UInt64 = 0
        while i < n { Crucible.zeroPage(lo + i * pageBytes); i += 1 }
        return lo
    }

    /// Takes a free frame, whose record is at `a`, out of the free list; it is allocated. Under the lock; the counts are the caller's.
    private static func unlink(_ a: UInt64) {
        let prev = Crucible.readWord(a), next = Crucible.readWord(a + 8) & 0xffff_ffff
        if prev == 0 { put(wFreeHead, next) } else { let p = recordAddress(prev << 12); Crucible.writeWord(p + 8, (Crucible.readWord(p + 8) & ~0xffff_ffff) | next) }
        if next != 0 { Crucible.writeWord(recordAddress(next << 12), prev) }
        Crucible.writeWord(a, 0); Crucible.writeWord(a + 8, UInt64(FrameState.allocated.rawValue) << 48)
    }

    /// `n` frames at consecutive addresses in `[from, to)`, zeroed, the first a multiple of `align` bytes (a power of two), for a device that
    /// reaches no others; `nil` when there is no such run. The search reads the records without the lock, as a hint, so it holds nobody up
    /// however long the range is; the run is then taken 64 frames a hold, and given back if another core has had one of them meanwhile.
    static func take(_ n: UInt64, from: UInt64, to: UInt64, align: UInt64) -> UInt64? {
        guard n > 0, align > 0, align <= 1 << 44, align & (align - 1) == 0 else { return nil }
        var r: UInt64 = 0
        while r < hword(wRanges) {
            let w = firstRange + r * 3, start = hword(w), end = min(to, start + hword(w + 1) * pageBytes)
            r += 1
            var first = up(max(from, start))
            while true {
                first = (first + align - 1) & ~(align - 1)
                guard first < end, n <= (end - first) / pageBytes else { break }
                var k: UInt64 = 0
                while k < n, Crucible.readWord(recordAddress(first + k * pageBytes) + 8) >> 48 == UInt64(FrameState.free.rawValue) { k += 1 }
                if k == n, claim(first, n) {
                    k = 0
                    while k < n { Crucible.zeroPage(first + k * pageBytes); k += 1 }
                    return first
                }
                first += (min(k, n - 1) + 1) * pageBytes                              // past the frame that is not free
            }
        }
        return nil
    }
    private static func claim(_ first: UInt64, _ n: UInt64) -> Bool {
        var k: UInt64 = 0
        while k < n {
            lock()
            let from = k
            while k < n, k - from < 64 {
                let a = recordAddress(first + k * pageBytes)
                guard Crucible.readWord(a + 8) >> 48 == UInt64(FrameState.free.rawValue) else { break }
                unlink(a); k += 1
            }
            put(wFree, hword(wFree) - (k - from)); put(wAllocated, hword(wAllocated) + (k - from))
            unlock()
            if k < n, k - from < 64 {
                while k > 0 { k -= 1; free(first + k * pageBytes) }
                return false
            }
        }
        return true
    }

    /// Gives an allocated frame back, to the contiguous pool if it is one of its frames. A frame that is not allocated (free, reserved, in a
    /// hole) is refused: `false`.
    @discardableResult static func free(_ pa: UInt64) -> Bool {
        let a = recordAddress(pa)
        if a != 0, Crucible.readWord(a + 8) >> 56 != 0 { return ContiguousPool.free(pa) }      // the mark never changes after boot
        lock(); defer { unlock() }
        guard a != 0, Crucible.readWord(a + 8) >> 48 == UInt64(FrameState.allocated.rawValue) else { return false }
        let head = hword(wFreeHead)
        Crucible.writeWord(a, 0)
        Crucible.writeWord(a + 8, (head & 0xffff_ffff) | UInt64(FrameState.free.rawValue) << 48)
        if head != 0 { Crucible.writeWord(recordAddress(head << 12), pa >> 12) }
        put(wFreeHead, pa >> 12); put(wFree, hword(wFree) + 1); put(wAllocated, hword(wAllocated) - 1)
        return true
    }

    // MARK: counts

    static var total: UInt64 { hword(wTotal) }
    /// The contiguous pool's frames count here as the others do; only `Contiguous` memory can be made of them.
    static var freeFrames: UInt64 { hword(wFree) + ContiguousPool.freeFrames }
    static var allocatedFrames: UInt64 { hword(wAllocated) + ContiguousPool.frames - ContiguousPool.freeFrames }
    static var reservedFrames: UInt64 { hword(wReserved) }
    /// Every frame is in exactly one state.
    static var balanced: Bool { freeFrames + allocatedFrames + reservedFrames == total }
}
