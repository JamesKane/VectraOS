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
// (nanoseconds, 0 none), 347 the first (earliest) thread, 348 the last. The entries are the waiting threads themselves, a doubly linked
// list through their records (Thread words 144..147), sorted by deadline, equal deadlines in the order they came. So the queue has no
// capacity and a wait never fails for want of room. Taking an entry off is O(1), and the earliest is the first. Entering one walks back
// from the last entry to its place: one step when its deadline is the latest (the usual case: waits made now with similar timeouts),
// and at worst one step per waiting thread, which the thread arena caps (Kernel.arenaFrames frames, 511 threads), so the work under the
// lock has a hard cap (docs/kernel/rules.md).

enum WaitKind: UInt64 { case none = 0, address = 1, signal = 2, call = 3, receive = 4, waitSet = 5, throttle = 6 }

enum Deadlines {
    private static let wLock: UInt64 = 340, wCount: UInt64 = 345, wSliceEnd: UInt64 = 346, wFirst: UInt64 = 347, wLast: UInt64 = 348
    /// A slice tick is a millisecond.
    static let sliceNanoseconds: UInt64 = 1_000_000

    private static func lock(_ r: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(r + wLock * 8)) }
    private static func unlock(_ r: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(r + wLock * 8)) }
    private static func get(_ r: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(r + w * 8) }
    private static func put(_ r: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(r + w * 8, v) }

    static func waiting(_ core: Int) -> UInt64 { get(Scheduler.rec(core), wCount) }

    /// Enters `t`, which is about to leave `core`, with its deadline. Never refused: the entry is the thread's own record.
    static func add(_ core: Int, _ t: UInt64, deadline: UInt64, kind: WaitKind, index: UInt64, generation: UInt64) {
        let r = Scheduler.rec(core)
        Thread.setWait(t, kind: kind, index: index, generation: generation, core: core + 1)
        lock(r)
        var after = get(r, wLast)
        while after != 0, Thread.deadline(after) > deadline { after = Thread.deadlinePrev(after) }     // bounded by the thread arena
        let before = after == 0 ? get(r, wFirst) : Thread.deadlineNext(after)
        Thread.setDeadline(t, deadline); Thread.setDeadlinePrev(t, after); Thread.setDeadlineNext(t, before)
        if after == 0 { put(r, wFirst, t) } else { Thread.setDeadlineNext(after, t) }
        if before == 0 { put(r, wLast, t) } else { Thread.setDeadlinePrev(before, t) }
        Thread.setDeadlineQueue(t, UInt64(core) + 1)
        put(r, wCount, get(r, wCount) + 1)
        unlock(r)
    }

    /// Unlinks `t` from `r`'s queue (under its lock; `t` is on it).
    private static func unlink(_ r: UInt64, _ t: UInt64) {
        let p = Thread.deadlinePrev(t), n = Thread.deadlineNext(t)
        if p == 0 { put(r, wFirst, n) } else { Thread.setDeadlineNext(p, n) }
        if n == 0 { put(r, wLast, p) } else { Thread.setDeadlinePrev(n, p) }
        Thread.setDeadlinePrev(t, 0); Thread.setDeadlineNext(t, 0); Thread.setDeadlineQueue(t, 0)
        put(r, wCount, get(r, wCount) - 1)
    }

    /// Takes `t`'s entry off (its wait ended some other way).
    static func remove(_ t: UInt64) {
        guard Thread.waitCore(t) != 0 else { return }
        _ = take(t)
        Thread.setWait(t, kind: .none, index: 0, generation: 0, core: 0)
    }
    /// Takes `t`'s entry off but keeps what it waits on: a call a server has taken has no deadline left (the deadline bounds the
    /// queue's wait only) yet is still a call.
    static func drop(_ t: UInt64) { _ = take(t) }

    /// Takes `t`'s entry off; `true` if this did (exactly one caller does: the expiry, a wake, a kill or a BIND).
    @discardableResult static func take(_ t: UInt64) -> Bool {
        let c = Thread.waitCore(t)
        guard c != 0 else { return false }
        let r = Scheduler.rec(Int(c - 1))
        lock(r)
        let took = Thread.deadlineQueue(t) == c
        if took { unlink(r, t) }
        unlock(r)
        Thread.clearWaitCore(t)
        return took
    }

    /// The earliest deadline on `core`, 0 when none.
    static func earliest(_ core: Int) -> UInt64 {
        let r = Scheduler.rec(core)
        lock(r)
        let f = get(r, wFirst)
        let d = f == 0 ? 0 : Thread.deadline(f)
        unlock(r)
        return d
    }

    /// Ends every wait on `core` whose deadline is at or before `now`: the thread is taken out of what it waits on and woken with
    /// `TimedOut`, unless something else woke it first.
    static func expire(_ core: Int, now: UInt64) {
        while let d = due(core, now: now) { end(d) }
    }

    /// A wait whose deadline came, as it was when its entry came off the queue: the thread, what it waited on, and which of its waits it was.
    /// `slot` is the thread's, pinned until `end` gives it back: a waker may win and the thread end meanwhile, and its record is still read.
    struct Due { let thread: UInt64, slot: UInt64?, kind: WaitKind, index: UInt64, generation: UInt64, serial: UInt64 }

    /// Takes the earliest entry of `core` off if it is due, and with it what the thread waits on, all under the queue's lock. While the entry
    /// is on the queue the wait it stands for is the thread's current one (a wake takes the entry off before the thread can run); once it
    /// is off, a waker may wake the thread and the thread may wait again, with a new entry, before `end` runs. So nothing about the wait
    /// is read, or cleared, after the lock drops: the clear would erase the new wait's core, and leave its entry on a queue for the
    /// thread's next wait to link twice.
    static func due(_ core: Int, now: UInt64) -> Due? {
        let r = Scheduler.rec(core)
        lock(r)
        let pick = get(r, wFirst)
        guard pick != 0, Thread.deadline(pick) <= now else { unlock(r); return nil }
        unlink(r, pick)                                                   // the entry goes first: a second pass cannot see it
        let i = Thread.selfIndex(pick)
        let d = Due(thread: pick, slot: Arena.pinPresent(Kernel.arena(.thread), i) ? i : nil, kind: Thread.waitKind(pick), index: Thread.waitIndex(pick), generation: Thread.waitGeneration(pick),
                    serial: Thread.waitSerial(pick))
        Thread.setWait(pick, kind: .none, index: 0, generation: 0, core: 0)
        unlock(r)
        return d
    }

    /// Ends the wait `d` took off: out of its object, if it is still in it and still that wait (its serial), and woken with TimedOut.
    static func end(_ d: Due) {
        defer { if let i = d.slot { Arena.unpin(Kernel.arena(.thread), i) } }
        if d.kind == .throttle { _ = Scheduler.releaseThrottled(d.thread); return }   // the refill is due: no status, it was not in a call
        if cancel(d.thread, kind: d.kind, index: d.index, generation: d.generation, serial: d.serial) {
            Crucible.setResult(Thread.registers(d.thread), 0, UInt64(Status.timedOut.rawValue))
            _ = Scheduler.wake(d.thread)
        }
    }

    /// Takes `t` out of the object it waits on. `true` if it was still there.
    static func cancelWait(_ t: UInt64) -> Bool { cancel(t, kind: Thread.waitKind(t), index: Thread.waitIndex(t), generation: Thread.waitGeneration(t)) }
    private static func cancel(_ t: UInt64, kind: WaitKind, index: UInt64, generation: UInt64, serial: UInt64? = nil) -> Bool {
        switch kind {
        case .address: return Wait.cancel(t, serial: serial)
        case .signal, .call, .receive:
            let k: Kind = kind == .signal ? .signal : .endpoint
            let base = Kernel.arena(k)
            guard case .pinned = Arena.pin(base, index, generation: generation) else { return false }   // gone: its end wakes the thread
            defer { Arena.unpin(base, index) }
            let rec = Arena.data(base, index)
            if kind == .signal { return Signals.cancel(rec, t, serial: serial) }
            return Ipc.cancel(rec, t, receiving: kind == .receive, serial: serial)
        case .waitSet:
            let base = Kernel.arena(.waitSet)
            guard case .pinned = Arena.pin(base, index, generation: generation) else { return false }
            defer { Arena.unpin(base, index) }
            return WaitSets.cancel(Arena.data(base, index), t, serial: serial)
        case .throttle: return take(t)                                     // waits on no object: whoever takes the deadline has it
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

    /// The first count of a counter of `hz` ticks a second, 0 at time 0, that is at or past `at`: rounded up, so a timer set for it is never early,
    /// and the last count there is if `at` lies past them all. In two parts, as the product does not fit 64 bits; the second fits below 18 GHz.
    static func count(atNanoseconds at: UInt64, hz: UInt64) -> UInt64 {
        let (seconds, over) = (at / 1_000_000_000).multipliedReportingOverflow(by: hz)
        let (count, past) = seconds.addingReportingOverflow((at % 1_000_000_000 * hz + 999_999_999) / 1_000_000_000)
        return over || past ? .max : count
    }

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
