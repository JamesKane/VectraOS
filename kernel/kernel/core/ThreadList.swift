// [BM] A list of waiting threads, in the order they came: an endpoint's callers and its receivers (Ipc.swift), a signal's waiters (Signal.swift).
// Linked both ways through the threads' own records, so it holds any number and taking one out, from anywhere, is one step; and each thread says
// which list it is in, so whether it is in this one needs no walk. A list is two words of its owner's record, the first and the last thread;
// `l` is their address. Everything here is under the owner's lock.
//
// A thread's words: 12 the next, 154 the one before, 155 the list (its address; 0 none).

enum ThreadList {
    static func first(_ l: UInt64) -> UInt64 { Crucible.readWord(l) }
    static func next(_ t: UInt64) -> UInt64 { Crucible.readWord(t + 12 * 8) }
    /// Whether `t` is in the list. A thread in another one changes this word under that one's lock, but never to `l`.
    static func holds(_ l: UInt64, _ t: UInt64) -> Bool { unsafe NativeWorld.load(Crucible.pointer(t + 155 * 8), .relaxed) == l }

    private static func setNext(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + 12 * 8, v) }
    private static func setBefore(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + 154 * 8, v) }
    private static func setIn(_ t: UInt64, _ l: UInt64) { unsafe NativeWorld.store(Crucible.pointer(t + 155 * 8), l, .relaxed) }

    static func push(_ l: UInt64, _ t: UInt64) {
        let last = Crucible.readWord(l + 8)
        setNext(t, 0); setBefore(t, last); setIn(t, l)
        if last == 0 { Crucible.writeWord(l, t) } else { setNext(last, t) }
        Crucible.writeWord(l + 8, t)
    }
    /// Takes `t`, which is in the list, out.
    static func remove(_ l: UInt64, _ t: UInt64) {
        let n = next(t), b = Crucible.readWord(t + 154 * 8)
        if b == 0 { Crucible.writeWord(l, n) } else { setNext(b, n) }
        if n == 0 { Crucible.writeWord(l + 8, b) } else { setBefore(n, b) }
        setNext(t, 0); setBefore(t, 0); setIn(t, 0)
    }
    static func pop(_ l: UInt64) -> UInt64 {
        let t = first(l)
        if t != 0 { remove(l, t) }
        return t
    }
}
