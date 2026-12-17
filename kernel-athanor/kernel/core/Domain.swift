// [BM] A Domain's address space (design 01 §2, 04 §3): its root in the machine's translation, and a list of mappings in one frame.
// A mapping is `[va, va + pages)` of a Memory object from page `offset`, with an access and a ceiling (what the mapper's right to
// the object allowed: `vm_protect` never rises above it, which is how data never becomes executable). Pages are mapped when they
// are touched (`fault`), or at once for an Eager object. No mapping is writable and executable.
//
// The record (one frame): word 0 root, 1 mapping count, 2 lock (slice 4's per-domain lock: held for one call), 4.. the mappings,
// four words each: va, pages | access << 56 | ceiling << 48, header | offset << 32, reserved. A domain holds at most 127.
// Every mapping holds one reference on its object's index header.

enum Domain {
    static let pageBytes: UInt64 = 4096
    static var firstMappable: UInt64 { Crucible.userBase }       // the lowest granules stay unmapped (04 §3); the machine says where user space starts
    static let capacity: UInt64 = 127
    private static let wRoot: UInt64 = 0, wCount: UInt64 = 1, wLock: UInt64 = 2, wTable: UInt64 = 3, wFirst: UInt64 = 4

    // MARK: lifetime

    /// A new domain: a record frame and an empty address space. Returns the record's address.
    static func create() -> UInt64? {
        guard let rec = FrameTable.alloc() else { return nil }
        guard let table = FrameTable.alloc(), CapTable.format(at: table, bytes: 4096) != nil else { FrameTable.free(rec); return nil }
        guard let root = Crucible.newRoot(tableFrame: { FrameTable.alloc() }) else { FrameTable.free(table); FrameTable.free(rec); return nil }
        Crucible.writeWord(rec + wTable * 8, table)
        Crucible.writeWord(rec + wRoot * 8, root); Crucible.writeWord(rec + wCount * 8, 0); Crucible.writeWord(rec + wLock * 8, 0)
        return rec
    }

    static func root(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wRoot * 8) }
    /// The domain's capability table (a frame).
    static func capTable(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wTable * 8) }
    static func mappingCount(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wCount * 8) }

    /// Unmaps everything, gives the objects' references back, frees the tables and the record.
    static func destroy(_ rec: UInt64) {
        while mappingCount(rec) > 0 { _ = unmapLocked(rec, va: mapping(rec, 0).va, pages: mapping(rec, 0).pages) }
        Crucible.destroyRoot(root(rec), release: { FrameTable.free($0) })
        FrameTable.free(capTable(rec))
        FrameTable.free(rec)
    }

    // MARK: the list

    struct Mapping { var va: UInt64; var pages: UInt64; var access: Access; var ceiling: Access; var header: UInt32; var offset: UInt64
        var end: UInt64 { va + pages * Domain.pageBytes } }

    private static func entry(_ rec: UInt64, _ i: UInt64) -> UInt64 { rec + (wFirst + i * 4) * 8 }

    static func mapping(_ rec: UInt64, _ i: UInt64) -> Mapping {
        let e = entry(rec, i)
        let w1 = Crucible.readWord(e + 8), w2 = Crucible.readWord(e + 16)
        return Mapping(va: Crucible.readWord(e), pages: w1 & 0xffff_ffff_ffff, access: Access(bits: UInt8(truncatingIfNeeded: w1 >> 56)),
                       ceiling: Access(bits: UInt8(truncatingIfNeeded: w1 >> 48)), header: UInt32(truncatingIfNeeded: w2), offset: w2 >> 32)
    }

    private static func store(_ rec: UInt64, _ i: UInt64, _ m: Mapping) {
        let e = entry(rec, i)
        Crucible.writeWord(e, m.va)
        Crucible.writeWord(e + 8, m.pages | UInt64(m.ceiling.bits) << 48 | UInt64(m.access.bits) << 56)
        Crucible.writeWord(e + 16, UInt64(m.header) | m.offset << 32)
    }

    private static func append(_ rec: UInt64, _ m: Mapping) {
        let n = mappingCount(rec)
        store(rec, n, m)
        Crucible.writeWord(rec + wCount * 8, n + 1)
    }

    private static func remove(_ rec: UInt64, _ i: UInt64) {
        let n = mappingCount(rec) - 1
        if i != n { store(rec, i, mapping(rec, n)) }
        Crucible.writeWord(rec + wCount * 8, n)
    }

    /// The mapping holding `va`, if any.
    static func find(_ rec: UInt64, _ va: UInt64) -> (index: UInt64, mapping: Mapping)? {
        var i: UInt64 = 0
        let n = mappingCount(rec)
        while i < n {
            let m = mapping(rec, i)
            if va >= m.va && va < m.end { return (i, m) }
            i += 1
        }
        return nil
    }

    private static func overlaps(_ rec: UInt64, _ a: UInt64, _ b: UInt64) -> Bool {
        var i: UInt64 = 0
        let n = mappingCount(rec)
        while i < n { let m = mapping(rec, i); if a < m.end && b > m.va { return true }; i += 1 }
        return false
    }

    /// The lowest free run of `bytes` from `firstMappable`.
    private static func gap(_ rec: UInt64, bytes: UInt64) -> UInt64? {
        var at = firstMappable
        while at + bytes <= Crucible.userLimit {
            var next: UInt64 = 0
            var i: UInt64 = 0
            let n = mappingCount(rec)
            while i < n { let m = mapping(rec, i); if at < m.end && at + bytes > m.va && m.end > next { next = m.end }; i += 1 }
            if next == 0 { return at }
            at = next
        }
        return nil
    }

    // MARK: vm_map, vm_unmap, vm_protect

    // Each call takes the domain's lock (word 2, 07 section 5.3 step 1) for the one step and gives it back. The lock is a leaf over the
    // frame table's and the page index's: nothing here waits on another object.
    private static func lock(_ rec: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(rec + wLock * 8)) }
    private static func unlock(_ rec: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(rec + wLock * 8)) }

    static func map(_ rec: UInt64, header: UInt32, objectPages: UInt64, offset: UInt64, pages: UInt64, hint: UInt64,
                    access: Access, ceiling: Access, eager: Bool) -> (Status, UInt64) {
        lock(rec); defer { unlock(rec) }
        return mapLocked(rec, header: header, objectPages: objectPages, offset: offset, pages: pages, hint: hint, access: access, ceiling: ceiling, eager: eager)
    }
    static func unmap(_ rec: UInt64, va: UInt64, pages: UInt64) -> Status { lock(rec); defer { unlock(rec) }; return unmapLocked(rec, va: va, pages: pages) }
    static func protect(_ rec: UInt64, va: UInt64, pages: UInt64, access: Access) -> Status {
        lock(rec); defer { unlock(rec) }
        return protectLocked(rec, va: va, pages: pages, access: access)
    }
    static func fault(_ rec: UInt64, _ va: UInt64, want: Access) -> Bool { lock(rec); defer { unlock(rec) }; return faultLocked(rec, va, want: want) }

    /// Maps `pages` pages of an object (`header`, of `objectPages` pages) from page `offset`. `hint` 0: the lowest free address.
    /// `ceiling` is what the mapper's rights to the object allow; `access` must be inside it and never write and execute.
    static func mapLocked(_ rec: UInt64, header: UInt32, objectPages: UInt64, offset: UInt64, pages: UInt64, hint: UInt64,
                    access: Access, ceiling: Access, eager: Bool) -> (Status, UInt64) {
        guard pages > 0, offset <= objectPages, pages <= objectPages - offset, access.bits & ~ceiling.bits == 0 else { return (.invalid, 0) }
        guard !access.isWX else { return (.noRights, 0) }
        guard access.bits != 0 else { return (.invalid, 0) }
        guard pages <= (Crucible.userLimit - firstMappable) / pageBytes else { return (.invalid, 0) }
        guard hint & (pageBytes - 1) == 0 else { return (.invalid, 0) }
        guard mappingCount(rec) < capacity else { return (.noMemory, 0) }
        let bytes = pages * pageBytes
        let at: UInt64
        if hint != 0 {
            guard hint >= firstMappable, hint + bytes <= Crucible.userLimit, !overlaps(rec, hint, hint + bytes) else { return (.invalid, 0) }
            at = hint
        } else {
            guard let g = gap(rec, bytes: bytes) else { return (.noMemory, 0) }
            at = g
        }
        let m = Mapping(va: at, pages: pages, access: access, ceiling: ceiling, header: header, offset: offset)
        MemoryObject.hold(header)
        append(rec, m)
        if eager {
            var p: UInt64 = 0
            while p < pages {
                if !faultLocked(rec, at + p * pageBytes, want: Access(bits: 0)) { _ = unmapLocked(rec, va: at, pages: pages); return (.noMemory, 0) }
                p += 1
            }
        }
        return (.ok, at)
    }

    /// Takes the pages of `[va, va + pages)` out of the address space: the machine unmaps them, the frames' mapping counts drop.
    private static func unmapPages(_ rec: UInt64, _ m: Mapping, from a: UInt64, to b: UInt64) {
        var v = a
        while v < b {
            if let pa = Crucible.unmap(root(rec), v) { CoreFrames.dropMapRef(UInt32(truncatingIfNeeded: pa >> 12)) }
            v += pageBytes
        }
    }

    /// vm_unmap: the part of every mapping inside `[va, va + pages)` goes. Holes are not an error.
    static func unmap(_ rec: UInt64, va: UInt64, length: UInt64) -> Status {
        guard length & (pageBytes - 1) == 0, length > 0 else { return .invalid }
        return unmap(rec, va: va, pages: length / pageBytes)
    }
    static func protect(_ rec: UInt64, va: UInt64, length: UInt64, prot: UInt64) -> Status {
        guard length & (pageBytes - 1) == 0, length > 0, let a = Syscall.access(prot) else { return .invalid }
        return protect(rec, va: va, pages: length / pageBytes, access: a)
    }

    static func unmapLocked(_ rec: UInt64, va: UInt64, pages: UInt64) -> Status {
        guard va & (pageBytes - 1) == 0, pages > 0, va >= firstMappable, va + pages * pageBytes <= Crucible.userLimit else { return .invalid }
        let a = va, b = va + pages * pageBytes
        // A mapping that strictly contains the range splits in two: that needs a slot, checked before anything changes.
        if let f = find(rec, a), f.mapping.va < a, b < f.mapping.end, find(rec, b - 1)?.index == f.index, mappingCount(rec) >= capacity { return .noMemory }
        var i: UInt64 = 0
        while i < mappingCount(rec) {
            let m = mapping(rec, i)
            guard a < m.end && b > m.va else { i += 1; continue }
            let lo = max(a, m.va), hi = min(b, m.end)
            unmapPages(rec, m, from: lo, to: hi)
            let left = lo > m.va, right = hi < m.end
            if !left && !right { MemoryObject.release(m.header); remove(rec, i); continue }       // all of it: the slot now holds another one
            if left {
                var l = m; l.pages = (lo - m.va) / pageBytes
                store(rec, i, l)
                if right {
                    var r = m; r.va = hi; r.pages = (m.end - hi) / pageBytes; r.offset = m.offset + (hi - m.va) / pageBytes
                    MemoryObject.hold(m.header); append(rec, r)
                }
            } else {
                var r = m; r.va = hi; r.pages = (m.end - hi) / pageBytes; r.offset = m.offset + (hi - m.va) / pageBytes
                store(rec, i, r)
            }
            i += 1
        }
        return .ok
    }

    /// vm_protect: `[va, va + pages)` must be mapped throughout; its access becomes `access`, inside each mapping's ceiling and never
    /// write and execute together. The pages already mapped change at once; the rest take it when touched.
    static func protectLocked(_ rec: UInt64, va: UInt64, pages: UInt64, access: Access) -> Status {
        guard va & (pageBytes - 1) == 0, pages > 0, va >= firstMappable, va + pages * pageBytes <= Crucible.userLimit else { return .invalid }
        guard !access.isWX else { return .noRights }
        guard access.bits != 0 else { return .invalid }
        let a = va, b = va + pages * pageBytes
        var v = a                                                      // mapped throughout, and inside every ceiling, before any change
        while v < b {
            guard let f = find(rec, v) else { return .invalid }
            if access.bits & ~f.mapping.ceiling.bits != 0 { return .noRights }
            v = min(b, f.mapping.end)
        }
        // Pieces: a mapping cut by the range becomes up to three, each holding the object. A full table refuses before it changes.
        var i: UInt64 = 0, splits: UInt64 = 0
        while i < mappingCount(rec) {
            let m = mapping(rec, i)
            if a < m.end && b > m.va { if m.va < a { splits += 1 }; if m.end > b { splits += 1 } }
            i += 1
        }
        guard mappingCount(rec) + splits <= capacity else { return .noMemory }
        i = 0
        while i < mappingCount(rec) {
            let m = mapping(rec, i)
            guard a < m.end && b > m.va else { i += 1; continue }
            let lo = max(a, m.va), hi = min(b, m.end)
            var mid = m; mid.va = lo; mid.pages = (hi - lo) / pageBytes; mid.offset = m.offset + (lo - m.va) / pageBytes; mid.access = access
            var v2 = lo
            while v2 < hi { _ = Crucible.protect(root(rec), v2, access); v2 += pageBytes }      // pages not yet touched are not mapped: no-op
            if lo > m.va {
                var l = m; l.pages = (lo - m.va) / pageBytes
                store(rec, i, l); MemoryObject.hold(m.header); append(rec, mid)
            } else { store(rec, i, mid) }
            if hi < m.end {
                var r = m; r.va = hi; r.pages = (m.end - hi) / pageBytes; r.offset = m.offset + (hi - m.va) / pageBytes
                MemoryObject.hold(m.header); append(rec, r)
            }
            i += 1
        }
        return .ok
    }

    // MARK: faults

    /// A touch of `va` that found no page mapped (or, for a write, a page without write access): makes the page present.
    /// `want` is what the touch needs (`Access(bits: 0)`: nothing, an Eager object being mapped). `false`: nothing is mapped there,
    /// the mapping does not allow it, or the frames ran out.
    static func faultLocked(_ rec: UInt64, _ va: UInt64, want: Access) -> Bool {
        guard let f = find(rec, va) else { return false }
        let m = f.mapping
        guard m.access.bits & want.bits == want.bits else { return false }
        let page = va & ~(pageBytes - 1)
        let frame = CorePages.writable(m.header, m.offset + (page - m.va) / pageBytes)      // a hole is filled with a zeroed page
        guard frame != 0 else { return false }
        if Crucible.translate(root(rec), page) != nil { return true }                        // another core filled it first: the access was checked above, retry
        guard Crucible.map(root(rec), page, UInt64(frame) << 12, m.access, tableFrame: { FrameTable.alloc() }) else { return false }
        CoreFrames.addMapRef(frame)
        return true
    }
}
