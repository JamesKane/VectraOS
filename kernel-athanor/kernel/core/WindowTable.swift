// [BM] Windows, their memory types and what they are divided into (design 05 §3). A window's type (Device, WriteCombine, Cached) is fixed when it is
// made and is every mapping's of it, so no page of a device is ever mapped with two: a window that overlaps a live one of another type is `busy`.
// The one exception is a window divided by its holder: a child of another type is made of a parent that has never been mapped, and from then on
// the parent never is (`busy`), so it stands in no other window's way. A window ends with its parent, at any depth.
//     lease op 1 WINDOW(parent, base, length, type): the parent a Lease (MANAGE), or a Window (DESTROY: its holder), `base` an offset into it
// The table (four frames, an entry a slot of the window arena, four words): the pages (as the arena's data word; 0: free), flags (the type, divided,
// mapped, claimed, the core severing its lease + 1, the lease's index + 1), the parent (index + 1 | generation << 16; 0: a lease made it) and the
// window's own generation. The lock is in the words past the last entry. An entry outlives its window until the mappings are gone from every domain,
// so a window of another type cannot be made over a page that some core can still reach by the old one. Every scan is of the 511 entries, under the lock: so the window arena has
// no more, on any machine (ArenaSizes.swift).

enum WindowTable {
    static let slots: UInt64 = 511, frames: UInt64 = 4
    private static let divided: UInt64 = 1 << 8, mapped: UInt64 = 1 << 9, claimed: UInt64 = 1 << 10
    nonisolated(unsafe) private static var stored: UInt64 = 0
    private static var table: UInt64 { unsafe stored }
    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(table + slots * 32)) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(table + slots * 32)) }
    private static func get(_ i: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(table + i * 32 + w * 8) }
    private static func put(_ i: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(table + i * 32 + w * 8, v) }

    static func boot() -> Bool {
        guard let f = FrameTable.allocRun(frames) else { return false }
        var w: UInt64 = 0
        while w < frames * 512 { Crucible.writeWord(f + w * 8, 0); w += 1 }
        unsafe stored = f
        return true
    }
    static func shutdown() {
        guard table != 0 else { return }
        var i: UInt64 = 0
        while i < frames { FrameTable.free(table + i << 12); i += 1 }
        unsafe stored = 0
    }

    /// Enters window `index` of the arena at `base`, its pages `data`, of `type`. `busy`: it overlaps one of another type that is not its own parent, or a parent that has
    /// been mapped. `revoked`: its lease has been severed since it was made.
    static func enter(_ base: UInt64, _ index: UInt64, generation: UInt64, data: UInt64, type: UInt64, lease: UInt64, parent: (index: UInt64, generation: UInt64)?) -> Status {
        guard index < slots else { return .noMemory }
        lock(); defer { unlock() }
        guard Arena.liveGeneration(base, index) == generation else { return .revoked }     // its severer has let the entry go, or will
        let first = Hardware.page(data), end = first + Hardware.pages(data)
        var divides = false, i: UInt64 = 0
        while i < slots {
            let d = get(i, 0)
            if d != 0, get(i, 1) & divided == 0, first < Hardware.page(d) + Hardware.pages(d), Hardware.page(d) < end, get(i, 1) & 3 != type {
                guard let parent, parent.index == i, get(i, 3) == parent.generation, get(i, 1) & mapped == 0 else { return .busy }
                divides = true
            }
            i += 1
        }
        if divides, let parent { put(parent.index, 1, get(parent.index, 1) | divided) }
        put(index, 0, data); put(index, 1, type | (lease + 1) << 32)
        put(index, 2, parent.map { ($0.index + 1) | $0.generation << 16 } ?? 0); put(index, 3, generation)
        return .ok
    }

    /// The type to map window `index` with; from here on it has been mapped. `nil`: it is divided.
    static func typeToMap(_ index: UInt64) -> UInt64? {
        lock(); defer { unlock() }
        let f = get(index, 1)
        guard f & divided == 0 else { return nil }
        put(index, 1, f | mapped)
        return f & 3
    }

    static func leave(_ index: UInt64) { lock(); put(index, 0, 0); unlock() }

    /// Ends window `i` (pinned by the caller): unmapped in every domain before its entry goes, and then every window made of it.
    static func end(_ arena: (Kind) -> UInt64, _ i: UInt64, generation g: UInt64) {
        endOne(arena, i, generation: g)
        while let o = orphan(arena(.window)) {
            guard case .pinned = Arena.pin(arena(.window), o.index, generation: o.generation) else { continue }      // another core ends it, and its children
            endOne(arena, o.index, generation: o.generation)
            Arena.unpin(arena(.window), o.index)
        }
    }
    private static func endOne(_ arena: (Kind) -> UInt64, _ i: UInt64, generation g: UInt64) {
        let mine = Arena.destroy(arena(.window), i, generation: g)
        Domain.severDevice(window: i + 1, domains: arena(.domain))                                   // under the pin: the index is not reused meanwhile
        if mine { leave(i) }
    }
    /// A window whose parent has ended, claimed: found once.
    private static func orphan(_ base: UInt64) -> (index: UInt64, generation: UInt64)? {
        lock(); defer { unlock() }
        var i: UInt64 = 0
        while i < slots {
            let p = get(i, 2)
            if get(i, 0) != 0, p != 0, get(i, 1) & claimed == 0, Arena.liveGeneration(base, (p & 0xffff) - 1) != p >> 16 {
                put(i, 1, get(i, 1) | claimed)
                return (i, get(i, 3))
            }
            i += 1
        }
        return nil
    }

    /// A lease's windows end together: each is destroyed and stays pinned, under this core's name, until `Domain.severDevice(lease:)` has taken the
    /// mappings of them all, and `severed` lets them go. (A core severs one lease at a time: nothing interrupts a call.)
    static func severing(_ base: UInt64, lease: UInt64) {
        let core = UInt64(Crucible.currentCore) + 1
        var next = Arena.next(base, 0)
        while let i = next {
            if let g = Arena.liveGeneration(base, i), Arena.tag(base, i) == lease + 1, case .pinned = Arena.pin(base, i, generation: g) {
                if Arena.destroy(base, i, generation: g) { lock(); put(i, 1, get(i, 1) & ~0xff_0000 | claimed | core << 16); unlock() } else { Arena.unpin(base, i) }
            }
            next = Arena.next(base, i + 1)
        }
    }
    static func severed(_ base: UInt64) {
        let core = UInt64(Crucible.currentCore) + 1
        var i: UInt64 = 0
        while i < slots {
            lock()
            let mine = get(i, 1) >> 16 & 0xff == core
            if mine { put(i, 0, 0); put(i, 1, 0) }
            unlock()
            if mine { Arena.unpin(base, i) }
            i += 1
        }
    }
}
