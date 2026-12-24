// [BM] The page index of a Memory object, and clone by SHARING INDEX NODES (design/04 §6, S5).
//
// An object's pages are a radix tree: a node is one frame of `fanout` entries; level 1 is a leaf
// node (its entries are page frames), level L points at level L-1 nodes; the root is level
// `height`. An entry is 0 (a hole), PENDING (a clone not yet done there) or a frame number.
// Every frame (node or page) has a sharer count: how many referrers hold it. A node whose
// count is above 1 is SHARED: it may be read but never written; to change it, `breakNode` copies
// it first and gives every child one more referrer.
//
// Clone does not visit pages. It builds a new private root and upper nodes, and for each
// level-`shareLevel` node adds one sharer and points at it: one STEP per such node (one per 2 MiB
// of 4 KiB pages at fanout 512). A clone is STEPPED, the object lock is dropped between steps,
// so a write to the SOURCE can arrive in the middle. The rule S5 found (see `writable`): before
// the source changes anything under a position the clone has not reached, the clone does that
// position first. Without it the clone is not "equal to the source at one moment".
//
// Single-threaded per object: the caller holds the object's lock for a call (07 §5.2). What is
// shared between objects, and may be dropped from two domains at once, is only the sharer COUNT,
// which is atomic and whose "was I last?" is the one decrement (`dropSharer`).

public protocol MemWorld {
    /// log2 of the entries per node. A frame is `1 << fanoutBits` words, and a page's contents too.
    static var fanoutBits: Int { get }
    /// A zeroed frame with one referrer; 0 if none is left. Frame numbers start at 1.
    static func alloc() -> UInt32
    static func sharers(_ f: UInt32) -> UInt64
    static func addSharer(_ f: UInt32)
    /// One atomic decrement. True if it took the count to zero: the caller then releases the
    /// frame's children and frees it.
    static func dropSharer(_ f: UInt32) -> Bool
    static func free(_ f: UInt32)
    static func load(_ f: UInt32, _ word: Int) -> UInt64
    static func store(_ f: UInt32, _ word: Int, _ value: UInt64)
    /// The whole frame.
    static func copy(_ to: UInt32, _ from: UInt32)
}

/// The deliberate breaks S5 must catch; the shipped policy is `SoundIndex`.
public protocol IndexFlaws {
    /// Which level's nodes a clone shares: 1 = leaf nodes (one step per 2 MiB at fanout 512).
    static var shareLevel: Int { get }
    /// A write to the source does not first let a clone in progress reach that position.
    static var noSourceProtect: Bool { get }
    /// A write never breaks a shared leaf node.
    static var skipLeafBreak: Bool { get }
    /// A hole is filled inside a shared leaf node without breaking it.
    static var fillHoleInShared: Bool { get }
    /// "Was I the last sharer?" is a read, then a decrement (check, then act).
    static var splitDecrement: Bool { get }
}
extension IndexFlaws {
    public static var shareLevel: Int { 1 }
    public static var noSourceProtect: Bool { false }
    public static var skipLeafBreak: Bool { false }
    public static var fillHoleInShared: Bool { false }
    public static var splitDecrement: Bool { false }
}
public enum SoundIndex: IndexFlaws {}

public enum Pages<W: MemWorld, F: IndexFlaws> {
    public static var pending: UInt64 { ~0 }
    static var bits: Int { W.fanoutBits }
    static var fanout: Int { 1 << W.fanoutBits }
    static var mask: UInt64 { UInt64(fanout - 1) }
    // Object header (a frame): word 0 the root, 1 the clone in progress (its header), 2 the height.
    static var rootWord: Int { 0 }
    static var cloneWord: Int { 1 }
    static var heightWord: Int { 2 }

    public static func height(_ obj: UInt32) -> Int { Int(W.load(obj, heightWord)) }
    @inline(__always) static func index(_ page: UInt64, level: Int) -> Int { Int((page >> UInt64(bits * (level - 1))) & mask) }
    public static func share(_ h: Int) -> Int { F.shareLevel < h ? F.shareLevel : h }

    /// How many steps a clone of an object this tall takes.
    public static func positions(height h: Int) -> UInt64 { 1 << UInt64(bits * (h - share(h))) }
    /// The clone position (the level-`shareLevel` node) that holds `page`.
    public static func position(of page: UInt64, height h: Int) -> UInt64 { page >> UInt64(bits * share(h)) }

    // MARK: Counting

    /// The one decrement; true if the caller must now release and free.
    static func lastDrop(_ f: UInt32) -> Bool {
        if F.splitDecrement {
            let before = W.sharers(f)
            _ = W.dropSharer(f)
            return before == 1
        }
        return W.dropSharer(f)
    }

    /// Releases a node's children (its frame is freed by the caller).
    static func releaseChildren(_ node: UInt32, level: Int) {
        for k in 0..<fanout {
            let e = W.load(node, k)
            if e == 0 || e == pending { continue }
            let f = UInt32(truncatingIfNeeded: e)
            if lastDrop(f) {
                if level > 1 { releaseChildren(f, level: level - 1) }
                W.free(f)
            }
        }
    }

    // MARK: Objects

    /// A new empty object `h` levels tall; its header frame, or 0 if out of memory.
    public static func create(height h: Int) -> UInt32 {
        let obj = W.alloc()
        if obj == 0 { return 0 }
        let root = W.alloc()
        if root == 0 { W.free(obj); return 0 }
        W.store(obj, rootWord, UInt64(root))
        W.store(obj, heightWord, UInt64(h))
        return obj
    }

    public static func destroy(_ obj: UInt32) {
        let clone = UInt32(truncatingIfNeeded: W.load(obj, cloneWord))
        if clone != 0 { cloneAbort(obj, clone) }       // a clone in progress dies with its source
        let root = UInt32(truncatingIfNeeded: W.load(obj, rootWord))
        if lastDrop(root) { releaseChildren(root, level: height(obj)); W.free(root) }
        W.free(obj)
    }

    /// Drops every page from `from` on (a shrink): whole subtrees past it are released, a node on the boundary is made private first. False if
    /// that copy ran out of memory (nothing is half done that a second call cannot finish).
    public static func truncate(_ obj: UInt32, from: UInt64) -> Bool {
        let root = UInt32(truncatingIfNeeded: W.load(obj, rootWord))
        return cut(root, level: height(obj), base: 0, from: from)
    }

    private static func cut(_ node: UInt32, level: Int, base: UInt64, from: UInt64) -> Bool {
        let span: UInt64 = 1 << UInt64(bits * (level - 1))
        for k in 0..<fanout {
            let childBase = base + UInt64(k) * span
            if childBase + span <= from { continue }
            let e = W.load(node, k)
            if e == 0 || e == pending { continue }
            var child = UInt32(truncatingIfNeeded: e)
            if childBase >= from {
                W.store(node, k, 0)
                if lastDrop(child) {
                    if level > 1 { releaseChildren(child, level: level - 1) }
                    W.free(child)
                }
            } else if level > 1 {                                   // the boundary: below it stays, so the node must be ours
                if W.sharers(child) > 1 {
                    child = breakNode(parent: node, at: k, child: child, level: level - 1)
                    if child == 0 { return false }
                }
                if !cut(child, level: level - 1, base: childBase, from: from) { return false }
            }
        }
        return true
    }

    /// The page frame holding `page`, or 0 for a hole. Never changes anything.
    public static func lookup(_ obj: UInt32, _ page: UInt64) -> UInt32 {
        var node = UInt32(truncatingIfNeeded: W.load(obj, rootWord))
        var level = height(obj)
        while level >= 1 {
            let e = W.load(node, index(page, level: level))
            if e == 0 { return 0 }
            if level == 1 { return UInt32(truncatingIfNeeded: e) }
            node = UInt32(truncatingIfNeeded: e)
            level -= 1
        }
        return 0
    }

    // MARK: Breaking shared frames

    /// `child` (referred to by `parent`'s word `at`) is shared: copy it, give the copy's own
    /// children one more referrer each, point the parent at the copy, drop this referrer of the
    /// original. The copy, or 0 if out of memory.
    static func breakNode(parent: UInt32, at: Int, child: UInt32, level: Int) -> UInt32 {
        let copy = W.alloc()
        if copy == 0 { return 0 }
        W.copy(copy, child)
        for k in 0..<fanout {
            let e = W.load(copy, k)
            if e != 0 && e != pending { W.addSharer(UInt32(truncatingIfNeeded: e)) }
        }
        W.store(parent, at, UInt64(copy))
        if lastDrop(child) {  // the other referrers went away meanwhile
            releaseChildren(child, level: level)
            W.free(child)
        }
        return copy
    }

    static func breakPage(parent: UInt32, at: Int, page: UInt32) -> UInt32 {
        let copy = W.alloc()
        if copy == 0 { return 0 }
        W.copy(copy, page)
        W.store(parent, at, UInt64(copy))
        if lastDrop(page) { W.free(page) }
        return copy
    }

    /// A page frame the caller may write, private to this object: every shared node on the path
    /// is broken, a hole is filled with a zeroed page, a shared page is copied. 0 if out of memory.
    public static func writable(_ obj: UInt32, _ page: UInt64) -> UInt32 {
        let h = height(obj)
        // The rule S5 found: let a clone in progress reach this position BEFORE it can change.
        if !F.noSourceProtect, W.load(obj, cloneWord) != 0 {
            if !cloneStep(obj, position(of: page, height: h)) { return 0 }
        }
        var parent = obj, at = rootWord
        var node = UInt32(truncatingIfNeeded: W.load(obj, rootWord))
        var level = h
        while true {
            // `node` is the level-`level` node `parent` refers to: private before it is written.
            if W.sharers(node) > 1 {
                let skip = level == 1 && (F.skipLeafBreak
                    || (F.fillHoleInShared && W.load(node, index(page, level: 1)) == 0))
                if !skip {
                    node = breakNode(parent: parent, at: at, child: node, level: level)
                    if node == 0 { return 0 }
                }
            }
            let i = index(page, level: level)
            var e = UInt32(truncatingIfNeeded: W.load(node, i))
            if level == 1 {
                if e == 0 {
                    e = W.alloc()
                    if e == 0 { return 0 }
                    W.store(node, i, UInt64(e))
                } else if W.sharers(e) > 1 {
                    e = breakPage(parent: node, at: i, page: e)
                }
                return e
            }
            if e == 0 {
                e = W.alloc()
                if e == 0 { return 0 }
                W.store(node, i, UInt64(e))
            }
            parent = node; at = i; node = e; level -= 1
        }
    }

    /// Puts `frame`, which the caller holds the one referrer of, in the hole at `page` of an object nobody else has seen (no node of it is
    /// shared, no clone is in progress); the object holds it from then on. False if out of memory: the frame is still the caller's.
    public static func place(_ obj: UInt32, _ page: UInt64, _ frame: UInt32) -> Bool {
        var node = UInt32(truncatingIfNeeded: W.load(obj, rootWord))
        var level = height(obj)
        while level > 1 {
            let i = index(page, level: level)
            var e = UInt32(truncatingIfNeeded: W.load(node, i))
            if e == 0 {
                e = W.alloc()
                if e == 0 { return false }
                W.store(node, i, UInt64(e))
            }
            node = e; level -= 1
        }
        W.store(node, index(page, level: 1), UInt64(frame))
        return true
    }

    // MARK: Stepped clone

    /// True while a clone of `src` is in progress (then `cloneBegin` refuses).
    public static func cloneBusy(_ src: UInt32) -> Bool { W.load(src, cloneWord) != 0 }

    /// Starts a clone of `src`: the new object's header, or 0 if out of memory or one is already
    /// in progress (`cloneBusy`). With
    /// `shareLevel >= height` the root itself is shared and the clone is already complete.
    /// Otherwise run `cloneStep` for every position, then `cloneEnd`.
    public static func cloneBegin(_ src: UInt32) -> UInt32 {
        if W.load(src, cloneWord) != 0 { return 0 }    // one clone in progress per source: refused
        let h = height(src)
        let dst = W.alloc()
        if dst == 0 { return 0 }
        W.store(dst, heightWord, UInt64(h))
        let srcRoot = UInt32(truncatingIfNeeded: W.load(src, rootWord))
        if share(h) >= h {
            W.addSharer(srcRoot)
            W.store(dst, rootWord, UInt64(srcRoot))
            return dst
        }
        let root = W.alloc()
        if root == 0 { W.free(dst); return 0 }
        for k in 0..<fanout { W.store(root, k, pending) }
        W.store(dst, rootWord, UInt64(root))
        W.store(src, cloneWord, UInt64(dst))
        return dst
    }

    /// Clones one position: shares the source's level-`shareLevel` node there (or records a hole).
    /// Idempotent; also what a write to the source runs first. False if out of memory.
    public static func cloneStep(_ src: UInt32, _ position: UInt64) -> Bool {
        let dst = UInt32(truncatingIfNeeded: W.load(src, cloneWord))
        if dst == 0 { return true }
        let h = height(src), s = share(h)
        var srcNode = UInt32(truncatingIfNeeded: W.load(src, rootWord))
        var dstNode = UInt32(truncatingIfNeeded: W.load(dst, rootWord))
        var level = h
        while level > s {
            let i = Int((position >> UInt64(bits * (level - s - 1))) & mask)
            let de = W.load(dstNode, i)
            let se = W.load(srcNode, i)
            if de == pending {
                if se == 0 { W.store(dstNode, i, 0); return true }        // a hole: all of it
                if level == s + 1 {
                    W.addSharer(UInt32(truncatingIfNeeded: se))             // share the node
                    W.store(dstNode, i, se)
                    return true
                }
                let n = W.alloc()                                           // a private upper node
                if n == 0 { return false }
                for k in 0..<fanout { W.store(n, k, pending) }
                W.store(dstNode, i, UInt64(n))
                dstNode = n
            } else {
                if de == 0 || level == s + 1 { return true }                // done already
                dstNode = UInt32(truncatingIfNeeded: de)
            }
            srcNode = UInt32(truncatingIfNeeded: se)
            level -= 1
        }
        return true
    }

    /// The clone has reached every position.
    public static func cloneEnd(_ src: UInt32) { W.store(src, cloneWord, 0) }

    /// Gives a clone up (out of memory, or the caller was cancelled): the half-built object is
    /// destroyed, the source goes back to ordinary writes. `dst` was never visible to anyone.
    public static func cloneAbort(_ src: UInt32, _ dst: UInt32) {
        W.store(src, cloneWord, 0)
        destroy(dst)
    }
}
