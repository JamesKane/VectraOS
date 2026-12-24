// [BM] An endpoint's badge values (design 03 §2): each live value with its count of live handles, or pending (its last handle closed, its
// BADGE_GONE notice not yet taken). An extendible hash, so that a server with a few sessions pays one page and one with thousands pays in
// proportion, and no step under the endpoint's lock touches more than one page of entries:
//   - the DIRECTORY is one frame: words 0 to 31 each name a leaf (0: none yet), chosen by the top five bits of the value's hash; word 32 the
//     values held (live and pending), at most `limit`.
//   - a LEAF is one frame of 256 pairs: pair 0 its header (word 0 its depth, word 1 its entries | its pending entries << 32), pairs 1 to 255
//     entries (value, state): state 0 free, `pending`, or the count of live handles. A leaf of depth d is named by every directory word whose
//     index shares its top d bits (of five); a full leaf below depth 5 splits in two, moving the entries of the next bit's half.
// Every step looks at one leaf (255 entries), one directory and, for a split, the two halves: bounded by the frame, as the one-frame table it
// replaces. A server picks its values; hashed, sequential or random values spread evenly over the 32 leaves, so `limit` (4096) is reached
// long before a leaf at depth 5 fills (255 each, 8160 in all). Values that all hash into one leaf stop at 255. The caller holds the
// endpoint's lock; a step that needs a frame says so, and is asked again with one (`spare`), taken with the lock dropped.

enum Badges {
    /// The values an endpoint holds at most, live or pending: 16 times the one frame's 256 it had, in at most 32 frames (128 KiB) of leaves.
    static let limit: UInt64 = 4096
    static let leaves: UInt64 = 32, depthMax: UInt64 = 5, entries: UInt64 = 255
    static let pending: UInt64 = 1 << 62
    private static let wHeld: UInt64 = 32

    enum Added { case done, full, needFrame }

    /// The directory index of `value`: the top five bits of a Fibonacci hash, which spreads sequential values evenly.
    static func slot(_ value: UInt64) -> UInt64 { (value &* 0x9e37_79b9_7f4a_7c15) >> (64 - depthMax) }

    private static func leaf(_ dir: UInt64, _ value: UInt64) -> UInt64 { Crucible.readWord(dir + slot(value) * 8) }
    private static func value(_ l: UInt64, _ i: UInt64) -> UInt64 { Crucible.readWord(l + i * 16) }
    private static func state(_ l: UInt64, _ i: UInt64) -> UInt64 { Crucible.readWord(l + i * 16 + 8) }
    private static func set(_ l: UInt64, _ i: UInt64, _ v: UInt64, _ s: UInt64) { Crucible.writeWord(l + i * 16, v); Crucible.writeWord(l + i * 16 + 8, s) }
    private static func depth(_ l: UInt64) -> UInt64 { Crucible.readWord(l) }
    private static func used(_ l: UInt64) -> UInt64 { Crucible.readWord(l + 8) & 0xffff_ffff }
    private static func pendingIn(_ l: UInt64) -> UInt64 { Crucible.readWord(l + 8) >> 32 }
    private static func count(_ l: UInt64, used u: UInt64, pending p: UInt64) { Crucible.writeWord(l + 8, u | p << 32) }

    static func held(_ dir: UInt64) -> UInt64 { Crucible.readWord(dir + wHeld * 8) }

    /// The entry of a live `value` in its leaf, or nil.
    private static func find(_ l: UInt64, _ v: UInt64) -> UInt64? {
        var i: UInt64 = 1
        while i <= entries {
            let s = state(l, i)
            if s != 0, s != pending, value(l, i) == v { return i }
            i += 1
        }
        return nil
    }
    private static func freeEntry(_ l: UInt64) -> UInt64? {
        var i: UInt64 = 1
        while i <= entries { if state(l, i) == 0 { return i }; i += 1 }
        return nil
    }

    /// A handle to `value` was made: its count goes up, or it is entered with a count of 1. `.needFrame`: ask again with a frame in `spare`
    /// (taken here when used, left otherwise); `.full` at `limit` values, or when the value's leaf is full at depth 5.
    static func add(_ dir: UInt64, _ v: UInt64, spare: inout UInt64) -> Added {
        var l = leaf(dir, v)
        if l == 0 {                                                                         // the first value: one leaf of depth 0 for every slot
            guard spare != 0 else { return .needFrame }
            l = spare; spare = 0
            var k: UInt64 = 0
            while k < leaves { Crucible.writeWord(dir + k * 8, l); k += 1 }
        }
        if let i = find(l, v) { Crucible.writeWord(l + i * 16 + 8, state(l, i) + 1); return .done }
        guard held(dir) < limit else { return .full }
        var splits: UInt64 = 0
        while splits <= depthMax {                                                          // each split halves the leaf's share; five at most
            if let i = freeEntry(l) {
                set(l, i, v, 1); count(l, used: used(l) + 1, pending: pendingIn(l))
                Crucible.writeWord(dir + wHeld * 8, held(dir) + 1)
                return .done
            }
            guard depth(l) < depthMax else { return .full }
            guard spare != 0 else { return .needFrame }
            split(dir, l, into: spare); spare = 0
            l = leaf(dir, v)
            splits += 1
        }
        return .full
    }

    /// Leaf `l` (depth d < 5) becomes two of depth d + 1: the directory words of the next bit's upper half name `n`, and the entries whose
    /// value hashes there move to it.
    private static func split(_ dir: UInt64, _ l: UInt64, into n: UInt64) {
        let d = depth(l), bit: UInt64 = 1 << (depthMax - 1 - d)
        Crucible.writeWord(l, d + 1); Crucible.writeWord(n, d + 1)
        var k: UInt64 = 0
        while k < leaves { if Crucible.readWord(dir + k * 8) == l, k & bit != 0 { Crucible.writeWord(dir + k * 8, n) }; k += 1 }
        var lu = used(l), lp = pendingIn(l), nu: UInt64 = 0, np: UInt64 = 0
        var i: UInt64 = 1
        while i <= entries {
            let s = state(l, i)
            if s != 0, slot(value(l, i)) & bit != 0 {
                nu += 1; set(n, nu, value(l, i), s); set(l, i, 0, 0)
                lu -= 1
                if s == pending { np += 1; lp -= 1 }
            }
            i += 1
        }
        count(l, used: lu, pending: lp); count(n, used: nu, pending: np)
    }

    /// A handle to `value` closed: its count goes down. Returns the count left (nil: no such live value). At 0 the entry is kept, pending, if
    /// `keep` (the endpoint lives: the server is to be told); otherwise it goes.
    static func drop(_ dir: UInt64, _ v: UInt64, keep: Bool) -> UInt64? {
        let l = leaf(dir, v)
        guard l != 0, let i = find(l, v) else { return nil }
        let c = state(l, i) - 1
        if c != 0 { Crucible.writeWord(l + i * 16 + 8, c); return c }
        if keep { Crucible.writeWord(l + i * 16 + 8, pending); count(l, used: used(l), pending: pendingIn(l) + 1); return 0 }
        set(l, i, 0, 0); count(l, used: used(l) - 1, pending: pendingIn(l))
        Crucible.writeWord(dir + wHeld * 8, held(dir) - 1)
        return 0
    }

    /// A pending value, taken (its entry free again): the next BADGE_GONE notice. nil if none is pending.
    static func takePending(_ dir: UInt64) -> UInt64? {
        var k: UInt64 = 0
        while k < leaves {
            let l = Crucible.readWord(dir + k * 8)
            if l != 0, pendingIn(l) != 0 {
                var i: UInt64 = 1
                while i <= entries {
                    if state(l, i) == pending {
                        let v = value(l, i)
                        set(l, i, 0, 0); count(l, used: used(l) - 1, pending: pendingIn(l) - 1)
                        Crucible.writeWord(dir + wHeld * 8, held(dir) - 1)
                        return v
                    }
                    i += 1
                }
            }
            k += 1
        }
        return nil
    }

    /// The live handles of `value` (0: none, or pending), for tests and inspection.
    static func handles(_ dir: UInt64, _ v: UInt64) -> UInt64 {
        let l = leaf(dir, v)
        guard l != 0, let i = find(l, v) else { return 0 }
        return state(l, i)
    }
    /// The leaves the table holds now (frames past the directory).
    static func leafCount(_ dir: UInt64) -> UInt64 {
        var n: UInt64 = 0, k: UInt64 = 0
        while k < leaves {
            let l = Crucible.readWord(dir + k * 8)
            if l != 0 {
                var j: UInt64 = 0, first = true
                while j < k { if Crucible.readWord(dir + j * 8) == l { first = false }; j += 1 }
                if first { n += 1 }
            }
            k += 1
        }
        return n
    }

    /// The endpoint has ended: every leaf, then the directory, goes back.
    static func free(_ dir: UInt64) {
        var k: UInt64 = 0
        while k < leaves {
            let l = Crucible.readWord(dir + k * 8)
            if l != 0 {
                var j = k
                while j < leaves { if Crucible.readWord(dir + j * 8) == l { Crucible.writeWord(dir + j * 8, 0) }; j += 1 }
                FrameTable.free(l)
            }
            k += 1
        }
        FrameTable.free(dir)
    }
}
