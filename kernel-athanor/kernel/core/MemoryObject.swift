// [BM] The Memory object (design 04 §1, §2, §6), the zero-filled kinds: a page index (lib/memory's radix tree) over frames from the
// frame table. The arena slot's data word holds `header frame | pages << 32`. A Zero object's pages appear on first touch; an
// Eager object's are all there at creation. The index header's referrer count is how many hold the object: the object itself and
// every mapping of it (a mapping is not a handle, 01 §1), so destroying the object leaves live mappings working, and the pages
// go with the last of them.
//
// Destroy is the two parts of 01 §3: `destroy` ends the object (part 1); the object's own reference goes in `CoreWorld.scrub`, after
// the last pin, wherever that is dropped.

enum MemoryObject {
    static let maxPages: UInt64 = 1 << 36
    static func pack(header: UInt32, pages: UInt64) -> UInt64 { UInt64(header) | pages << 32 }
    static func header(_ data: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: data) }
    static func pages(_ data: UInt64) -> UInt64 { data >> 32 }

    /// The index height that covers `pages` pages (512 to a node).
    static func height(for pages: UInt64) -> Int {
        var h = 1, reach: UInt64 = 512
        while reach < pages { reach <<= 9; h += 1 }
        return h
    }

    /// Makes an object of `pages` pages in `arena`. `eager`: every page is allocated now.
    static func create(_ arena: UInt64, pages: UInt64, eager: Bool, owner: UInt64 = 0) -> (index: UInt64, generation: UInt64)? {
        guard pages > 0, pages <= maxPages else { return nil }
        let obj = CorePages.create(height: height(for: pages))
        guard obj != 0 else { return nil }
        if eager {
            var p: UInt64 = 0
            while p < pages {
                if CorePages.writable(obj, p) == 0 { CorePages.destroy(obj); return nil }
                p += 1
            }
        }
        guard let made = Arena.allocate(arena, data: pack(header: obj, pages: pages), owner: owner) else { CorePages.destroy(obj); return nil }
        return made
    }

    /// An object of `pages` pages at consecutive physical addresses, the first a multiple of 2^`alignLog2` bytes, from the contiguous pool, or, for a
    /// device that does not reach all of that, from the free RAM in `reach`: every page is there now, and each frame goes back where it was as the last holder of the object (a handle, a mapping, a stream's pin) lets go.
    /// (Nothing shares a page of an object yet; a clone of this kind will have to be given its pages, not share them, or a write moves one.)
    static func createContiguous(_ arena: UInt64, pages: UInt64, alignLog2: UInt64, owner: UInt64, flags: UInt64 = 0,
                                 reach: (base: UInt64, end: UInt64) = (0, ~0)) -> (index: UInt64, generation: UInt64)? {
        guard pages > 0, pages <= maxPages else { return nil }
        let pool = ContiguousPool.base, inPool = reach.base <= pool && reach.end >= pool + ContiguousPool.frames * 4096
        guard let run = inPool ? ContiguousPool.alloc(pages, alignLog2: alignLog2)
                : FrameTable.take(pages, from: reach.base, to: reach.end, align: 1 << max(alignLog2, 12)) else { return nil }
        let obj = CorePages.create(height: height(for: pages))
        var p: UInt64 = 0
        while obj != 0, p < pages, CorePages.place(obj, p, CoreFrames.adopt(run + p * 4096)) { p += 1 }
        if p == pages {
            CoreFrames.store(obj, 3, pages); CoreFrames.store(obj, 4, flagContiguous | flags)
            if flags & flagUncached != 0 { dropCached(obj, pages) }
            if let made = Arena.allocate(arena, data: pack(header: obj, pages: pages), owner: owner) { return made }
        }
        while p < pages { FrameTable.free(run + p * 4096); p += 1 }                              // those the object did not get
        if obj != 0 { CorePages.destroy(obj) }
        return nil
    }

    /// An object no mapping of which is cached: all its pages are there now, and nothing of them is left in a cache before the first mapping.
    static func createUncached(_ arena: UInt64, pages: UInt64, owner: UInt64) -> (index: UInt64, generation: UInt64)? {
        guard pages > 0, pages <= maxPages else { return nil }
        let obj = CorePages.create(height: height(for: pages))
        guard obj != 0 else { return nil }
        var p: UInt64 = 0
        while p < pages { guard CorePages.writable(obj, p) != 0 else { CorePages.destroy(obj); return nil }; p += 1 }
        CoreFrames.store(obj, 3, pages); CoreFrames.store(obj, 4, flagUncached)
        dropCached(obj, pages)
        guard let made = Arena.allocate(arena, data: pack(header: obj, pages: pages), owner: owner) else { CorePages.destroy(obj); return nil }
        return made
    }
    private static func dropCached(_ h: UInt32, _ pages: UInt64) {
        var p: UInt64 = 0
        while p < pages { let f = CorePages.lookup(h, p); if f != 0 { Crucible.dropCached(UInt64(f) << 12) }; p += 1 }
    }

    /// The object ends: no new handle resolves (part 1). Its own reference goes when the last pin does (part 2: `CoreWorld.scrub`),
    /// so a step on another core that still holds it reads intact pages. Mappings keep the pages.
    static func destroy(_ arena: UInt64, _ index: UInt64, generation: UInt64) { Arena.destroy(arena, index, generation: generation) }

    // Resizable and Paged objects (04 §6): header-frame words 3 size (pages now), 4 flags, 5 the stream attachments, 6 to 8 the pager
    // (endpoint index + 1, generation, badge), 9 the lock of every object's page index and size, 10 a resize in progress. The flags and the
    // pager are written before the object has a handle, and never again.
    static let flagResizable: UInt64 = 1, flagPaged: UInt64 = 2, flagContiguous: UInt64 = 4, flagUncached: UInt64 = 8
    static func flags(_ h: UInt32) -> UInt64 { CoreFrames.load(h, 4) }
    /// The size as it was a moment ago, to report. Whoever acts on it compares under the object's lock instead (`inside`).
    static func size(_ h: UInt32) -> UInt64 { unsafe NativeWorld.load(word(h, 3), .acquire) }
    static func attachments(_ h: UInt32) -> UInt64 { unsafe NativeWorld.load(word(h, 5), .acquire) }
    private static func word(_ h: UInt32, _ i: UInt64) -> UnsafeMutableRawPointer { unsafe Crucible.pointer((UInt64(h) << 12) + i * 8) }
    static func pager(_ h: UInt32) -> (index: UInt64, generation: UInt64, badge: UInt64)? {
        let i = CoreFrames.load(h, 6)
        return i == 0 ? nil : (i - 1, CoreFrames.load(h, 7), CoreFrames.load(h, 8))
    }

    /// A resizable and/or paged object: the arena word holds the most it may reach (`maxPages`, or `pages` when only paged); `pages` is the size now.
    static func createFlagged(_ arena: UInt64, pages: UInt64, maxPages: UInt64, flags: UInt64, pager: (index: UInt64, generation: UInt64, badge: UInt64)?, owner: UInt64) -> (index: UInt64, generation: UInt64)? {
        guard pages > 0, maxPages >= pages, maxPages <= Self.maxPages else { return nil }
        let obj = CorePages.create(height: height(for: maxPages))
        guard obj != 0 else { return nil }
        CoreFrames.store(obj, 3, pages); CoreFrames.store(obj, 4, flags)
        if let p = pager { CoreFrames.store(obj, 6, p.index + 1); CoreFrames.store(obj, 7, p.generation); CoreFrames.store(obj, 8, p.badge) }
        guard let made = Arena.allocate(arena, data: pack(header: obj, pages: maxPages), owner: owner) else { CorePages.destroy(obj); return nil }
        return made
    }

    // The object's lock (header word 9) guards its page index, which lib/memory's `Pages` leaves to its caller, and its size. An object is mapped
    // in several domains, and a fault holds its own domain's lock only: without this one, two domains that touch a hole at once each fill it,
    // and one keeps a page the object no longer names, so what either writes there the other never sees. A leaf but for the frame table's: it
    // is taken under a domain's lock, never before one, and held for one page's work.
    //
    // A resize is longer than one page's work, so it does not hold the lock: it claims the object (word 10, under the lock), and a second one
    // meanwhile is refused. A shrink stores the new size, takes the pages past it out of every mapping (`Domain.sever`, each domain under its own
    // lock), frees them (`CorePages.truncate`) and gives the claim up. Everything else that uses a page (a fault, a supply, an attach, a look)
    // compares the page with the size in the same hold of the lock as it uses the index. Holds come one after another, so each is one of two:
    //   before the hold that stored the smaller size: a fault there still has its domain's lock, and keeps it until the page is mapped, so
    //   `sever`, which comes to that domain afterwards, waits for it and finds the mapping; a supply's page is in the index for `truncate` to
    //   find; an attach is counted, and that hold saw the count and refused the shrink;
    //   after it: the page is past the size, and is refused.
    // So from then until the claim is given up, the index past the size is the shrink's alone, which is why `truncate` needs no lock: the nodes
    // it goes through stay, and the entries it clears nobody else reads or writes (no node is shared: nothing clones an object). A grow
    // must claim too, so none can let a page back in before the shrink that takes it away is done; the claim given up under the lock shows the
    // next holder the cleared entries.
    private static func lock(_ h: UInt32) { unsafe CoreWorld.lock(word(h, 9)) }
    private static func unlock(_ h: UInt32) { unsafe CoreWorld.unlock(word(h, 9)) }
    /// Whether page `p` is in the object now (the lock held). One that is neither resizable nor paged has no size here: its mapper checked.
    private static func inside(_ h: UInt32, _ p: UInt64) -> Bool { flags(h) == 0 || p < CoreFrames.load(h, 3) }

    /// Changes the size of a resizable object. The old size with `ok`; `busy` while another resize runs, or for a shrink while pages are
    /// kept (`keep`), the size as it was; `noMemory` if a shrink could not finish: the size is the new one, and the same call finishes it.
    static func resize(_ h: UInt32, to pages: UInt64) -> (status: Status, old: UInt64) {
        lock(h)
        let old = CoreFrames.load(h, 3)
        guard CoreFrames.load(h, 10) == 0, pages >= old || attachments(h) == 0 else { unlock(h); return (.busy, old) }
        CoreFrames.store(h, 10, 1)
        unsafe NativeWorld.store(word(h, 3), pages, .release)
        unlock(h)
        var done = true
        if pages <= old {                                                 // a shrink, or the call that finishes one
            Domain.sever(header: h, from: pages)
            done = CorePages.truncate(h, from: pages)
        }
        lock(h); CoreFrames.store(h, 10, 0); unlock(h)
        return (done ? .ok : .noMemory, old)
    }

    /// Keeps the pages of a resizable object where they are until `letGo`: no shrink meanwhile. `false` if it has fewer than `end` pages now.
    /// (A fixed object keeps its pages as long as it lives.)
    static func keep(_ h: UInt32, upTo end: UInt64) -> Bool {
        guard flags(h) & flagResizable != 0 else { return true }
        lock(h); defer { unlock(h) }
        guard end <= CoreFrames.load(h, 3) else { return false }
        _ = unsafe NativeWorld.fetchAdd(word(h, 5), 1, .acqRel)
        return true
    }
    /// `keep` once more, for who has one: the pages can't have gone.
    static func keepAgain(_ h: UInt32) {
        if flags(h) & flagResizable != 0 { _ = unsafe NativeWorld.fetchAdd(word(h, 5), 1, .acqRel) }
    }
    /// One atomic add, no lock: a stream can end where no lock may be taken (`CoreWorld.scrub`).
    static func letGo(_ h: UInt32) {
        if flags(h) & flagResizable != 0 { _ = unsafe NativeWorld.fetchAdd(word(h, 5), 0 &- 1, .acqRel) }
    }

    /// The frame of page `p`, 0 for a hole or a page past the size.
    static func present(_ h: UInt32, _ p: UInt64) -> UInt32 {
        lock(h); defer { unlock(h) }
        return inside(h, p) ? CorePages.lookup(h, p) : 0
    }
    /// The frame of page `p`, private to the object, a hole filled with a zeroed page first; 0 if no frame is free or `p` is past the size.
    static func fill(_ h: UInt32, _ p: UInt64) -> UInt32 {
        lock(h); defer { unlock(h) }
        return inside(h, p) ? CorePages.writable(h, p) : 0
    }

    enum Touched { case frame(UInt32), past, hole, noFrame }
    /// What a touch of page `p` finds, all of it at one moment: the page (a hole filled with zeroes), the end of the object, a hole of a paged
    /// object, which is its pager's to fill, or no free frame.
    static func touch(_ h: UInt32, _ p: UInt64) -> Touched {
        lock(h); defer { unlock(h) }
        guard inside(h, p) else { return .past }
        if flags(h) & flagPaged != 0, CorePages.lookup(h, p) == 0 { return .hole }
        let f = CorePages.writable(h, p)
        return f == 0 ? .noFrame : .frame(f)
    }

    enum Supplied { case filled, there, past, noFrame }
    /// Fills the hole at `p` with a copy of `frame` (0: zeroes), whole before any fault can find it. A page that is there is left as it is.
    static func supply(_ h: UInt32, _ p: UInt64, copyOf frame: UInt32) -> Supplied {
        lock(h); defer { unlock(h) }
        guard inside(h, p) else { return .past }
        guard CorePages.lookup(h, p) == 0 else { return .there }
        let f = CorePages.writable(h, p)
        guard f != 0 else { return .noFrame }
        if frame != 0 { CoreFrames.copy(f, frame) }
        return .filled
    }

    static func hold(_ header: UInt32) { CoreFrames.addSharer(header) }
    static func release(_ header: UInt32) {
        guard CoreFrames.dropSharer(header) else { return }
        if flags(header) & flagUncached != 0 { dropCached(header, CoreFrames.load(header, 3)) }         // what a core read ahead through the direct map
        CorePages.destroy(header)
    }
}
