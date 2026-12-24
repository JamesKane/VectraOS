// [BM] Waiting threads in order of a key: a core's deadlines, by time (Deadlines.swift), and the threads that wait at addresses, by address and
// domain (Wait.swift). A balanced binary tree (AVL: the two sides of a thread differ by one level at most) linked through the threads' own records,
// so it holds any number and entering one, taking one out from anywhere, and finding a key each take at most about 1.44 log2(n) steps: 19 levels for
// the 8175 threads of the largest arena. Threads with equal keys are in the order they came. Everything here is under the owner's lock.
//
// `r` is the address of the word that holds the top thread. A thread's words, from the tree's first: the thread below on the left, on the right,
// above it with its own height in the low 12 bits (a record is a page), and the key's two words.

struct ThreadTree {
    /// The byte offset of the tree's words in a thread's record: a thread is in one tree of each kind at most.
    let at: UInt64
    static var byDeadline: ThreadTree { ThreadTree(at: 160 * 8) }
    static var byAddress: ThreadTree { ThreadTree(at: 168 * 8) }

    private func left(_ t: UInt64) -> UInt64 { Crucible.readWord(t + at) }
    private func right(_ t: UInt64) -> UInt64 { Crucible.readWord(t + at + 8) }
    private func above(_ t: UInt64) -> UInt64 { Crucible.readWord(t + at + 16) & ~0xfff }
    private func height(_ t: UInt64) -> UInt64 { t == 0 ? 0 : Crucible.readWord(t + at + 16) & 0xfff }
    private func setLeft(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + at, v) }
    private func setRight(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + at + 8, v) }
    private func setAbove(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + at + 16, v | height(t)) }
    private func setHeight(_ t: UInt64, _ h: UInt64) { Crucible.writeWord(t + at + 16, above(t) | h) }
    func key(_ t: UInt64) -> (UInt64, UInt64) { (Crucible.readWord(t + at + 24), Crucible.readWord(t + at + 32)) }

    // MARK: looking

    /// The first thread whose key is `k` or more, 0 if there is none.
    func lowest(_ r: UInt64, _ k: (UInt64, UInt64)) -> UInt64 {
        var t = Crucible.readWord(r), found: UInt64 = 0
        while t != 0 { if key(t) < k { t = right(t) } else { found = t; t = left(t) } }
        return found
    }
    /// The one after `t`, 0 if it is the last.
    func next(_ t: UInt64) -> UInt64 {
        var x = right(t)
        if x != 0 { while left(x) != 0 { x = left(x) }; return x }
        x = t
        var p = above(x)
        while p != 0, right(p) == x { x = p; p = above(p) }
        return p
    }

    // MARK: changing

    func insert(_ r: UInt64, _ t: UInt64, _ k: (UInt64, UInt64)) {
        var p: UInt64 = 0, x = Crucible.readWord(r), before = false
        while x != 0 { p = x; before = k < key(x); x = before ? left(x) : right(x) }              // an equal key: after it
        setLeft(t, 0); setRight(t, 0); Crucible.writeWord(t + at + 16, p | 1)
        Crucible.writeWord(t + at + 24, k.0); Crucible.writeWord(t + at + 32, k.1)
        if p == 0 { Crucible.writeWord(r, t) } else if before { setLeft(p, t) } else { setRight(p, t) }
        balance(r, p)
    }

    /// Takes `t`, which is in the tree, out.
    func remove(_ r: UInt64, _ t: UInt64) {
        let l = left(t), g = right(t)
        var from = above(t)
        if l == 0 || g == 0 { put(r, l | g, for: t, under: from) }
        else {
            let s = next(t)                                                                      // the lowest on the right takes its place
            from = above(s)
            if from == t { from = s } else { put(r, right(s), for: s, under: from); setRight(s, g); setAbove(g, s) }
            setLeft(s, l); setAbove(l, s)
            put(r, s, for: t, under: above(t))
            setHeight(s, height(t))
        }
        var w: UInt64 = 0
        while w < 5 { Crucible.writeWord(t + at + w * 8, 0); w += 1 }
        balance(r, from)
    }

    /// `new` (0: nothing) stands where `old` does under `p`, or at the top.
    private func put(_ r: UInt64, _ new: UInt64, for old: UInt64, under p: UInt64) {
        if p == 0 { Crucible.writeWord(r, new) } else if left(p) == old { setLeft(p, new) } else { setRight(p, new) }
        if new != 0 { setAbove(new, p) }
    }
    private func measure(_ t: UInt64) { setHeight(t, max(height(left(t)), height(right(t))) + 1) }

    /// Something below `x` changed: up from it, each height is set and a side two levels taller is turned over, until one is as tall as it was.
    private func balance(_ r: UInt64, _ x: UInt64) {
        var x = x
        while x != 0 {
            let was = height(x), l = left(x), g = right(x)
            if height(l) > height(g) + 1 {
                if height(left(l)) < height(right(l)) { turnLeft(r, l) }
                turnRight(r, x); x = above(x)
            } else if height(g) > height(l) + 1 {
                if height(right(g)) < height(left(g)) { turnRight(r, g) }
                turnLeft(r, x); x = above(x)
            } else { measure(x) }
            if height(x) == was { return }
            x = above(x)
        }
    }
    /// The one on the right of `x` takes its place, and `x` goes below it on the left.
    private func turnLeft(_ r: UInt64, _ x: UInt64) {
        let y = right(x), m = left(y)
        put(r, y, for: x, under: above(x))
        setRight(x, m); if m != 0 { setAbove(m, x) }
        setLeft(y, x); setAbove(x, y)
        measure(x); measure(y)
    }
    private func turnRight(_ r: UInt64, _ x: UInt64) {
        let y = left(x), m = right(y)
        put(r, y, for: x, under: above(x))
        setLeft(x, m); if m != 0 { setAbove(m, x) }
        setRight(y, x); setAbove(x, y)
        measure(x); measure(y)
    }

    /// How tall the tree is, -1 if a link, a height, the balance or the order is wrong (tests).
    func check(_ r: UInt64) -> Int { Crucible.readWord(r) != 0 && above(Crucible.readWord(r)) != 0 ? -1 : check(Crucible.readWord(r), above: 0) }
    private func check(_ t: UInt64, above p: UInt64) -> Int {
        guard t != 0 else { return 0 }
        guard above(t) == p else { return -1 }
        let l = check(left(t), above: t), g = check(right(t), above: t)
        guard l >= 0, g >= 0, abs(l - g) <= 1, UInt64(max(l, g) + 1) == height(t) else { return -1 }
        if left(t) != 0, key(t) < key(left(t)) { return -1 }
        if right(t) != 0, key(right(t)) < key(t) { return -1 }
        return max(l, g) + 1
    }
}
