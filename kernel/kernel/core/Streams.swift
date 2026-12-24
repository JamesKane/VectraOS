// [BM] What a Stream (Hardware.swift, design 05 §5) lets its device reach: for each page of each memory, how many times it is attached. Kept as runs of
// pages with the same count, in a sorted list by memory and page (RangeList.swift), so a buffer attached in calls that follow on is one record,
// and one attached twice is one record counted twice. `attach` counts every page of its range once more and `detach` once less, whole or not
// at all; a detach may name a part of what an attach did, or what several did, as long as every page of it is attached.
//
// A record holds one reference on its memory, and one keep against a shrink (MemoryObject.keep), so neither asks this list anything. Under the
// stream's lock a call looks at the root, one chunk and the records in its own range, at most as many as its pages (`maxPagesPerCall`).
//
// The stream's record: word 0 lock, 1 requester id, 2 to 4 the reach (base, end, offset; end 0: all of RAM), 8 on the list's root.

enum Streams {
    /// Records a stream may have. The list has room for some more, which a detach that leaves two ends of a run may take when an attach may not.
    static let maxAttachments: UInt64 = 2048, maxPagesPerCall: UInt64 = 512
    /// A page of a memory, as the list orders them: only the first 2^32 of a memory can be attached.
    static let maxPage: UInt64 = 1 << 32

    /// Pages `[low, end)` of a memory, each attached `count` times.
    struct Run: RangeEntry {
        var low: UInt64, end: UInt64, count: UInt64
        static var chunks: UInt64 { 18 }
        var marked: Bool { false }
        static func read(_ at: UInt64) -> Run { Run(low: Crucible.readWord(at), end: Crucible.readWord(at + 8), count: Crucible.readWord(at + 16)) }
        func write(_ at: UInt64) { Crucible.writeWord(at, low); Crucible.writeWord(at + 8, end); Crucible.writeWord(at + 16, count); Crucible.writeWord(at + 24, 0) }
        var header: UInt32 { UInt32(truncatingIfNeeded: low >> 32) }
    }
    typealias Runs = RangeList<Run>

    private static let wLock: UInt64 = 0, wId: UInt64 = 1, wRuns: UInt64 = 8
    private static func lock(_ s: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(s + wLock * 8)) }
    private static func unlock(_ s: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(s + wLock * 8)) }
    private static func runs(_ s: UInt64) -> UInt64 { s + wRuns * 8 }

    static func create(requester: UInt64) -> UInt64? {
        guard let s = FrameTable.alloc() else { return nil }
        Crucible.writeWord(s + wId * 8, requester)
        Runs.format(runs(s))
        return s
    }
    /// How many records it has.
    static func records(_ s: UInt64) -> UInt64 { lock(s); defer { unlock(s) }; return Runs.count(runs(s)) }

    /// The physical addresses the device reaches, and what one is more than the device's own for it (modulo 2^64).
    struct Reach: Equatable {
        var base: UInt64 = 0, end: UInt64 = ~0, offset: UInt64 = 0
        var range: (base: UInt64, end: UInt64) { (base, end) }
    }
    static func reach(_ s: UInt64) -> Reach { lock(s); defer { unlock(s) }; return reachLocked(s) }
    private static func reachLocked(_ s: UInt64) -> Reach {
        let end = Crucible.readWord(s + 3 * 8)
        return end == 0 ? Reach() : Reach(base: Crucible.readWord(s + 2 * 8), end: end, offset: Crucible.readWord(s + 4 * 8))
    }
    static func narrow(_ s: UInt64, to r: Reach) -> Status {
        lock(s); defer { unlock(s) }
        let now = reachLocked(s)
        guard r.base >= now.base, r.end <= now.end, now == Reach() || r.offset == now.offset else { return .invalid }
        guard Runs.count(runs(s)) == 0 else { return .busy }
        Crucible.writeWord(s + 2 * 8, r.base); Crucible.writeWord(s + 3 * 8, r.end); Crucible.writeWord(s + 4 * 8, r.offset)
        return .ok
    }
    /// The device address of page `index` of `header` (no IOMMU); `nil`: the device does not reach it.
    static func deviceAddress(_ header: UInt32, _ index: UInt64, _ r: Reach) -> UInt64? {
        let at = UInt64(MemoryObject.present(header, index)) << 12
        return at >= r.base && at < r.end ? at &- r.offset : nil
    }

    /// Counts `pages` pages from `first` once more, whose device addresses were made by `reach`: `limit` if the stream would have too many records or
    /// its reach is another by now, `noMemory` if a record's frame is not to be had; nothing is attached then. The caller keeps the memory meanwhile.
    static func attach(_ s: UInt64, header: UInt32, first: UInt64, pages: UInt64, reach: Reach) -> Status {
        let l = runs(s), low = UInt64(header) << 32 | first, end = low + pages
        lock(s); defer { unlock(s) }
        guard reachLocked(s) == reach else { return .limit }
        var at = low, st = cut(l, low, limit: maxAttachments)
        if st == .ok { st = cut(l, end, limit: maxAttachments) }
        while st == .ok, at < end {                                                // a run that is there counts on; between two of them a new one begins
            let next = Runs.from(l, at).map { ($0, Runs[l, $0]) }
            if let (p, r) = next, r.low == at {
                Runs.update(l, p, Run(low: r.low, end: r.end, count: r.count + 1)); at = r.end
            } else {
                let to = min(end, next?.1.low ?? end)
                if at == low, to == end, let p = Runs.below(l, low), Runs[l, p].end == low, Runs[l, p].count == 1, Runs[l, p].header == header {
                    Runs.replace(l, p, Run(low: Runs[l, p].low, end: end, count: 1)); break          // the run before goes on: no record more
                }
                st = room(l, limit: maxAttachments)
                if st == .ok { add(l, Run(low: at, end: to, count: 1)); at = to }
            }
        }
        if st != .ok { uncount(l, low, at) }                                       // takes no room
        join(l, low, end)
        return st
    }

    /// Counts the range once less: `invalid`, and nothing changed, if a page of it is not attached. A part taken out of a run leaves its two ends,
    /// or ends counted differently, which is a record more: `noMemory` or `limit`, and nothing changed, if it is not to be had.
    static func detach(_ s: UInt64, header: UInt32, first: UInt64, pages: UInt64) -> Status {
        let l = runs(s), low = UInt64(header) << 32 | first, end = low + pages
        MemoryObject.hold(header); defer { MemoryObject.release(header) }          // the last reference goes when the lock is free: a memory's end frees all its pages
        lock(s); defer { unlock(s) }
        var at = low, p = Runs.find(l, low)
        while at < end { guard let q = p, Runs[l, q].low <= at else { return .invalid }; at = Runs[l, q].end; p = Runs.after(l, q) }
        if let q = Runs.find(l, low), Runs[l, q].count == 1, Runs[l, q].low == low || Runs[l, q].end == end, Runs[l, q].end >= end {
            let r = Runs[l, q]                                                     // the whole of a run, or an end of it: no room taken
            if r.low == low, r.end == end { drop(l, q) } else { Runs.replace(l, q, r.low == low ? Run(low: end, end: r.end, count: 1) : Run(low: r.low, end: low, count: 1)) }
            return .ok
        }
        var st = cut(l, low, limit: Runs.capacity)
        if st == .ok { st = cut(l, end, limit: Runs.capacity) }
        if st == .ok { uncount(l, low, end) }
        join(l, low, end)
        return st
    }

    /// The stream is gone and nobody else has it: everything is let go, and no lock is held while a memory's pages are freed.
    static func close(_ s: UInt64) {
        let l = runs(s)
        while let p = Runs.last(l) {
            let header = Runs[l, p].header
            Runs.remove(l, p)
            MemoryObject.letGo(header); MemoryObject.release(header)
            Watchdog.step()
        }
        Runs.free(l)
        FrameTable.free(s)
    }

    // MARK: records, under the lock

    private static func room(_ l: UInt64, limit: UInt64) -> Status {
        guard Runs.count(l) < limit else { return .limit }
        return Runs.reserve(l, 1) ? .ok : .noMemory
    }
    private static func add(_ l: UInt64, _ r: Run) { MemoryObject.hold(r.header); MemoryObject.keepAgain(r.header); Runs.insert(l, r) }
    /// Never the memory's last reference: who calls has the memory.
    private static func drop(_ l: UInt64, _ p: RangePlace) { let h = Runs[l, p].header; Runs.remove(l, p); MemoryObject.letGo(h); MemoryObject.release(h) }
    /// A run with `x` inside it becomes two that meet there.
    private static func cut(_ l: UInt64, _ x: UInt64, limit: UInt64) -> Status {
        guard let p = Runs.find(l, x), Runs[l, p].low < x else { return .ok }
        let st = room(l, limit: limit), r = Runs[l, p]
        guard st == .ok else { return st }
        Runs.replace(l, p, Run(low: r.low, end: x, count: r.count))
        add(l, Run(low: x, end: r.end, count: r.count))
        return .ok
    }
    /// Every run in `[low, end)`, which begin and end with it, counts one less; one that comes to none goes.
    private static func uncount(_ l: UInt64, _ low: UInt64, _ end: UInt64) {
        var at = low
        while at < end, let p = Runs.find(l, at) {
            let r = Runs[l, p]
            at = r.end
            if r.count > 1 { Runs.update(l, p, Run(low: r.low, end: r.end, count: r.count - 1)) } else { drop(l, p) }
        }
    }
    /// Runs from the one that ends at `low` to the one that begins at `end` that meet and count the same become one.
    private static func join(_ l: UInt64, _ low: UInt64, _ end: UInt64) {
        var at = low > 0 ? low - 1 : 0
        while at <= end, let p = Runs.from(l, at), let q = Runs.after(l, p) {
            let a = Runs[l, p], b = Runs[l, q]
            guard a.low <= end else { return }
            if a.end == b.low, a.count == b.count, a.header == b.header { drop(l, q); Runs.replace(l, p, Run(low: a.low, end: b.end, count: a.count)); at = a.low }
            else { at = a.end }
        }
    }
}
