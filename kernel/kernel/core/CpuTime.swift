// [BM] The CPU time of a domain (D232): how long its threads have held a core, in nanoseconds. Generic over where the words live (`CpuTimeWorld`), so
// that the model checker runs the file the kernel compiles (kernel/tests/Model/CpuTimeModel.swift).
//
// Each thread has one word: what it has run, and, while it runs, that less the time it began at, which is negative. So a reader has a thread's total and the
// stretch it is in from one load, and nothing can tear. Only the core a thread runs on writes its word (`begins`, `stops`), but for the end, when it runs no more.
//
// A thread's end moves its time to its domain (`ends`): taken from the thread first, then added, so a reader may miss it in between and never has it twice.
// The reader takes what has ended first and the threads after it, for the same reason, and the clock before any thread: a thread that stops meanwhile
// then has its own time, not more. What it misses it has given out before, perhaps, so the most that was told is kept (`told`), and no reading is less.
// It can be ahead by the few steps between a core's look at the clock and its store, no more.

protocol CpuTimeWorld {
    static func now() -> UInt64
    static func ran(_ thread: UInt64) -> UInt64
    static func setRan(_ thread: UInt64, _ v: UInt64)
    /// The thread's word, which is 0 from here on.
    static func takeRan(_ thread: UInt64) -> UInt64
    static func ended(_ domain: UInt64) -> UInt64
    static func addEnded(_ domain: UInt64, _ v: UInt64)
    /// The larger of what was told and `v`, in one step; what it was.
    static func raiseTold(_ domain: UInt64, _ v: UInt64) -> UInt64
}

enum CpuTime<W: CpuTimeWorld> {
    /// `thread` gets a core, at `now`.
    static func begins(_ thread: UInt64, at now: UInt64) { W.setRan(thread, W.ran(thread) &- now) }
    /// It leaves it, at `now`: before anyone else may run or end it.
    static func stops(_ thread: UInt64, at now: UInt64) { W.setRan(thread, W.ran(thread) &+ now) }
    /// It has ended, and is still counted in `domain`.
    static func ends(_ thread: UInt64, in domain: UInt64) {
        let ran = W.takeRan(thread)
        if ran != 0 { W.addEnded(domain, ran) }
    }
    /// What the threads of `domain` have run; `threads` calls its argument with each of them that there is.
    static func total(_ domain: UInt64, threads: ((UInt64) -> Void) -> Void) -> UInt64 {
        var sum = W.ended(domain)
        let now = W.now()
        threads { t in
            let w = W.ran(t), running = w >> 63 != 0, upToNow = running ? w &+ now : w
            if upToNow >> 63 == 0 { sum &+= upToNow }                              // else it began after `now`, with less before that
        }
        return max(W.raiseTold(domain, sum), sum)
    }
}
