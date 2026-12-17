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
    static func destroy(_ arena: UInt64, _ index: UInt64) { Arena.destroy(arena, index) }

    static func hold(_ header: UInt32) { CoreFrames.addSharer(header) }
    static func release(_ header: UInt32) { if CoreFrames.dropSharer(header) { CorePages.destroy(header) } }
}
