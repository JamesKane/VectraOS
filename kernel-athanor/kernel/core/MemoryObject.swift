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

    /// An object of `pages` pages at consecutive physical addresses, the first a multiple of 2^`alignLog2` bytes, from the contiguous pool: every
    /// page is there now, and each frame goes back to the pool as the last holder of the object (a handle, a mapping, a stream's pin) lets go.
    /// (Nothing shares a page of an object yet; a clone of this kind will have to be given its pages, not share them, or a write moves one.)
    static func createContiguous(_ arena: UInt64, pages: UInt64, alignLog2: UInt64, owner: UInt64) -> (index: UInt64, generation: UInt64)? {
        guard pages > 0, pages <= maxPages, let run = ContiguousPool.alloc(pages, alignLog2: alignLog2) else { return nil }
        let obj = CorePages.create(height: height(for: pages))
        var p: UInt64 = 0
        while obj != 0, p < pages, CorePages.place(obj, p, CoreFrames.adopt(run + p * 4096)) { p += 1 }
        if p == pages {
            CoreFrames.store(obj, 3, pages); CoreFrames.store(obj, 4, flagContiguous)
            if let made = Arena.allocate(arena, data: pack(header: obj, pages: pages), owner: owner) { return made }
        }
        while p < pages { FrameTable.free(run + p * 4096); p += 1 }                              // those the object did not get
        if obj != 0 { CorePages.destroy(obj) }
        return nil
    }

    /// The object ends: no new handle resolves (part 1). Its own reference goes when the last pin does (part 2: `CoreWorld.scrub`),
    /// so a step on another core that still holds it reads intact pages. Mappings keep the pages.
    static func destroy(_ arena: UInt64, _ index: UInt64, generation: UInt64) { Arena.destroy(arena, index, generation: generation) }

    // Resizable and Paged objects (04 §6): header-frame words 3 size (pages now), 4 flags, 5 the stream attachments, 6 to 8 the pager
    // (endpoint index + 1, generation, badge), 9 the lock of every object's page index.
    static let flagResizable: UInt64 = 1, flagPaged: UInt64 = 2, flagContiguous: UInt64 = 4
    static func flags(_ h: UInt32) -> UInt64 { CoreFrames.load(h, 4) }
    static func size(_ h: UInt32) -> UInt64 { CoreFrames.load(h, 3) }
    static func setSize(_ h: UInt32, _ pages: UInt64) { unsafe NativeWorld.store(word(h, 3), pages, .seqCst) }
    // A shrink and a stream's attach each publish, then look (sequentially consistent): a shrink stores the size, then reads the
    // attachments; an attach counts itself, then reads the size. One of them sees the other, so no attached page is freed (04 §2).
    static func currentSize(_ h: UInt32) -> UInt64 { unsafe NativeWorld.load(word(h, 3), .seqCst) }
    static func attachments(_ h: UInt32) -> UInt64 { unsafe NativeWorld.load(word(h, 5), .seqCst) }
    static func countAttach(_ h: UInt32, _ delta: UInt64) { _ = unsafe NativeWorld.fetchAdd(word(h, 5), delta, .seqCst) }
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

    // The object's lock (header word 9) guards its page index, which lib/memory's `Pages` leaves to its caller. An object is mapped in several
    // domains, and a fault holds its own domain's lock only: without this one, two domains that touch a hole at once each fill it, and one
    // keeps a page the object no longer names, so what either writes there the other never sees. A leaf but for the frame table's: it is
    // taken under a domain's lock, never before one, and held for one page's work.
    private static func lock(_ h: UInt32) { unsafe CoreWorld.lock(word(h, 9)) }
    private static func unlock(_ h: UInt32) { unsafe CoreWorld.unlock(word(h, 9)) }

    /// The frame of page `p`, 0 for a hole.
    static func present(_ h: UInt32, _ p: UInt64) -> UInt32 {
        lock(h); defer { unlock(h) }
        return CorePages.lookup(h, p)
    }
    /// The frame of page `p`, private to the object, a hole filled with a zeroed page first; 0 if no frame is free.
    static func fill(_ h: UInt32, _ p: UInt64) -> UInt32 {
        lock(h); defer { unlock(h) }
        return CorePages.writable(h, p)
    }
    /// Fills the hole at `p` with a copy of `frame` (0: zeroes), whole before any fault can find it. `false` if no frame is free; `nil`
    /// if the page is there already, which is left as it is.
    static func supply(_ h: UInt32, _ p: UInt64, copyOf frame: UInt32) -> Bool? {
        lock(h); defer { unlock(h) }
        guard CorePages.lookup(h, p) == 0 else { return nil }
        let f = CorePages.writable(h, p)
        guard f != 0 else { return false }
        if frame != 0 { CoreFrames.copy(f, frame) }
        return true
    }

    static func hold(_ header: UInt32) { CoreFrames.addSharer(header) }
    static func release(_ header: UInt32) { if CoreFrames.dropSharer(header) { CorePages.destroy(header) } }
}
