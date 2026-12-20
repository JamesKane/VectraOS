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

    /// The object ends: no new handle resolves (part 1). Its own reference goes when the last pin does (part 2: `CoreWorld.scrub`),
    /// so a step on another core that still holds it reads intact pages. Mappings keep the pages.
    static func destroy(_ arena: UInt64, _ index: UInt64, generation: UInt64) { Arena.destroy(arena, index, generation: generation) }

    // Resizable and Paged objects (04 §6): header-frame words 3 size (pages now), 4 flags, 5 the stream attachments, 6 to 8 the pager
    // (endpoint index + 1, generation, badge).
    static let flagResizable: UInt64 = 1, flagPaged: UInt64 = 2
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

    static func hold(_ header: UInt32) { CoreFrames.addSharer(header) }
    static func release(_ header: UInt32) { if CoreFrames.dropSharer(header) { CorePages.destroy(header) } }
}
