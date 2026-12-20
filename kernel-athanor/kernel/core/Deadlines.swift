// [BM] The per-core timer queue (design 06 §4, 07 §5.2): the deadlines of waits. A thread that waits with a deadline is entered on the
// queue of the core it blocked on; when the time comes, THAT core's timer takes it off, and it ends the wait by taking the thread out
// of what it waits on (the signal's waiters, the endpoint's queues, the wait table) under that object's own lock. Whoever takes the
// thread out of the object first wins: a waker, or the deadline. The loser finds the thread gone and does nothing, so a wait ends once.
//
// Lock order: the object's lock, then the core's deadline lock (an `add` happens under the object's lock); the expiry takes the
// deadline lock alone, drops it, then the object's. The object is PINNED across the cancel (kind, arena index, generation: the thread's
// words 117..119), so an object that ends meanwhile is never read after it is freed; its own end then wakes the thread.
//
// The queue lives in the core's scheduler record: word 340 the lock (alone in its line: 344 on), 345 the count, 346 the slice's end
// (nanoseconds, 0 none), entries from 352: (deadline, thread) pairs. At most 80 waits with deadlines per core; beyond it the wait
// fails `Limit` (a bound, not a hidden allocation).

enum WaitKind: UInt64 { case none = 0, address = 1, signal = 2, call = 3, receive = 4, waitSet = 5, throttle = 6 }

enum Deadlines {
    static let capacity: UInt64 = 80
    private static let wLock: UInt64 = 340, wCount: UInt64 = 345, wSliceEnd: UInt64 = 346, wEntries: UInt64 = 352
    /// A slice tick is a millisecond.
    static let sliceNanoseconds: UInt64 = 1_000_000

    private static func lock(_ r: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(r + wLock * 8)) }
    private static func unlock(_ r: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(r + wLock * 8)) }
    private static func count(_ r: UInt64) -> UInt64 { Crucible.readWord(r + wCount * 8) }
    private static func entry(_ r: UInt64, _ i: UInt64) -> UInt64 { r + (wEntries + i * 2) * 8 }

    static func waiting(_ core: Int) -> UInt64 { count(Scheduler.rec(core)) }

    /// Enters `t`, which is about to leave `core`, with its deadline. `false`: the queue is full.
    static func add(_ core: Int, _ t: UInt64, deadline: UInt64, kind: WaitKind, index: UInt64, generation: UInt64) -> Bool {
        let r = Scheduler.rec(core)
        lock(r)
        let n = count(r)
        guard n < capacity else { unlock(r); return false }
        Crucible.writeWord(entry(r, n), deadline); Crucible.writeWord(entry(r, n) + 8, t)
        Crucible.writeWord(r + wCount * 8, n + 1)
        unlock(r)
        Thread.setWait(t, kind: kind, index: index, generation: generation, core: core + 1)
        return true
    }

    /// Takes `t`'s entry off (its wait ended some other way).
    static func remove(_ t: UInt64) {
        guard Thread.waitCore(t) != 0 else { return }
        drop(t)
        Thread.setWait(t, kind: .none, index: 0, generation: 0, core: 0)
    }
    /// Takes `t`'s entry off but keeps what it waits on: a call a server has taken has no deadline left (the deadline bounds the
    /// queue's wait only) yet is still a call.
    static func drop(_ t: UInt64) {
        let c = Thread.waitCore(t)
        guard c != 0 else { return }
        let r = Scheduler.rec(Int(c - 1))
        lock(r)
        var i: UInt64 = 0
        let n = count(r)
        while i < n {
            if Crucible.readWord(entry(r, i) + 8) == t {
                let last = n - 1
                Crucible.writeWord(entry(r, i), Crucible.readWord(entry(r, last))); Crucible.writeWord(entry(r, i) + 8, Crucible.readWord(entry(r, last) + 8))
                Crucible.writeWord(r + wCount * 8, last)
                break
            }
            i += 1
        }
        unlock(r)
        Thread.clearWaitCore(t)
    }

    /// The earliest deadline on `core`, 0 when none.
    static func earliest(_ core: Int) -> UInt64 {
        let r = Scheduler.rec(core)
        lock(r)
        var best: UInt64 = 0, i: UInt64 = 0
        while i < count(r) { let d = Crucible.readWord(entry(r, i)); if best == 0 || d < best { best = d }; i += 1 }
        unlock(r)
        return best
    }

    /// Ends every wait on `core` whose deadline is at or before `now`: the thread is taken out of what it waits on and woken with
    /// `TimedOut`, unless something else woke it first.
    static func expire(_ core: Int, now: UInt64) {
        let r = Scheduler.rec(core)
        while true {
            lock(r)
            var pick: UInt64 = 0, i: UInt64 = 0
            while i < count(r) { if Crucible.readWord(entry(r, i)) <= now { pick = Crucible.readWord(entry(r, i) + 8); break }; i += 1 }
            unlock(r)
            if pick == 0 { return }
            let kind = Thread.waitKind(pick), index = Thread.waitIndex(pick), generation = Thread.waitGeneration(pick)
            remove(pick)                                                  // the entry goes first: a second pass cannot see it
            if kind == .throttle { _ = Scheduler.releaseThrottled(pick); continue }    // the refill is due: no status, it was not in a call
            if cancel(pick, kind: kind, index: index, generation: generation) {
                Crucible.setResult(Thread.registers(pick), 0, UInt64(Status.timedOut.rawValue))
                _ = Scheduler.wake(pick)
            }
        }
    }

    /// Takes `t` out of the object it waits on. `true` if it was still there.
    static func cancelWait(_ t: UInt64) -> Bool { cancel(t, kind: Thread.waitKind(t), index: Thread.waitIndex(t), generation: Thread.waitGeneration(t)) }
    private static func cancel(_ t: UInt64, kind: WaitKind, index: UInt64, generation: UInt64) -> Bool {
        switch kind {
        case .address: return Wait.cancel(t)
        case .signal, .call, .receive:
            let k: Kind = kind == .signal ? .signal : .endpoint
            let base = Kernel.arena(k)
            guard case .pinned = Arena.pin(base, index, generation: generation) else { return false }   // gone: its end wakes the thread
            defer { Arena.unpin(base, index) }
            let rec = Arena.data(base, index)
            if kind == .signal { return Signals.cancel(rec, t) }
            return Ipc.cancel(rec, t, receiving: kind == .receive)
        case .waitSet:
            let base = Kernel.arena(.waitSet)
            guard case .pinned = Arena.pin(base, index, generation: generation) else { return false }
            defer { Arena.unpin(base, index) }
            return WaitSets.cancel(Arena.data(base, index), t)
        case .throttle: return true                                        // waits on no object: only the deadline holds it
        case .none: return false
        }
    }
}

// MARK: the slice's end, and what the core's timer is set to
extension Deadlines {
    /// A thread has just been given the core: its slice ends a slice from now.
    static func beginSlice(_ core: Int, now: UInt64) {
        let t = Scheduler.current(core)
        Crucible.writeWord(Scheduler.rec(core) + wSliceEnd * 8, t == 0 ? 0 : now + Thread.slice(t) * sliceNanoseconds)
    }
    static func sliceEnd(_ core: Int) -> UInt64 { Crucible.readWord(Scheduler.rec(core) + wSliceEnd * 8) }

    /// Sets this core's timer to the sooner of the slice's end and the earliest deadline, or stops it when there is neither.
    static func program(_ core: Int) {
        var at = sliceEnd(core)
        let d = earliest(core)
        if d != 0, at == 0 || d < at { at = d }
        if Scheduler.current(core) != 0 { let n = Sample.next(core); if n != 0, at == 0 || n < at { at = n } }          // the sampler's next tick, while a thread runs
        let w = Watchdog.next(core)
        if w != 0, at == 0 || w < at { at = w }                                                                              // the stuck report, if asked for
        if at == 0 { Crucible.stopTimer() } else { Crucible.armTimer(atNanoseconds: at) }
    }
}
