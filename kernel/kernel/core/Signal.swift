// [BM] Signal, bit mode (design 03 §3): 64 sticky bits. `signal_raise` ORs bits in; `signal_wait(mask)` takes the bits of `mask` that are
// set (clearing them) or sleeps until a raise sets one. A raise that wakes a waiter hands it the bits and clears them in the same step,
// under the signal's lock, so two waiters never share one raise and a raise is never lost. Not yet: timeline mode, poison, watchers
// (Wait_Set), a deadline (needs the per-core timer queue, slice 5f).
//
// A raise looks at every waiter, and drops the lock after every `looks` of them. The raises of a signal are counted, and each waiter says which of
// them looked at it last, or was the last as it came (it took what it wanted of the bits then, so none need look at it). So the walk that is
// going on is the signal's, not the raiser's: a raise that finds one adds its bits, counts every waiter as not looked at, and takes the walk over
// from where it stands, round past the last waiter to the first; the raiser that had it goes. Hence a raiser looks at each waiter at most once, a
// waiter's turn comes within one round of the first raise after it slept, however many more follow, and a walk ends with no waiter whose
// bits are set. A waiter that leaves (a timeout, a kill) moves the walk on if it stands there. A walk's raiser has the signal pinned, so
// the signal ends (`close`) only after it. Model: kernel/tests/Model/RaiseModel.swift.
//
// Record (one frame): word 0 lock, 1 bits, 2 first waiter, 3 last waiter (thread records: ThreadList.swift), 4 waiters, 10 where the walk is (0:
// past the last), 11 the raises, 12 the waiters the last raise has yet to look at (0: no walk). Words 5 to 9 are a Line's (Hardware.swift), 16 on the
// watchers' (WaitSet.swift).
// A waiter's mask is in its record (`Thread.waitMask`).

enum Signals {
    static let raiseRight = Rights.raise, waitRight = Rights.waitFor
    private static let wLock: UInt64 = 0, wBits: UInt64 = 1, wFirst: UInt64 = 2, wWaiters: UInt64 = 4, wAt: UInt64 = 10, wRaise: UInt64 = 11, wLeft: UInt64 = 12
    static let looks = 64

    static func create() -> UInt64? { FrameTable.alloc() }
    private static func lock(_ s: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(s + wLock * 8)) }
    private static func unlock(_ s: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(s + wLock * 8)) }
    private static func get(_ s: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(s + w * 8) }
    private static func put(_ s: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(s + w * 8, v) }
    private static func list(_ s: UInt64) -> UInt64 { s + wFirst * 8 }
    static func bits(_ s: UInt64) -> UInt64 { get(s, wBits) }
    static func lockRecord(_ s: UInt64) { lock(s) }
    static func unlockRecord(_ s: UInt64) { unlock(s) }
    static func waiters(_ s: UInt64) -> UInt64 { get(s, wWaiters) }

    /// ORs `raised` in and wakes every waiter whose mask now has a bit set, giving it those bits.
    static func raise(_ s: UInt64, _ raised: UInt64, handOver hands: Hands = .no) {
        lock(s)
        put(s, wBits, get(s, wBits) | raised)
        let told = WaitSets.post(s, bits: raised, handOver: hands), mine = get(s, wRaise) + 1
        if get(s, wLeft) == 0 { put(s, wAt, ThreadList.first(list(s))) }                              // no walk is going on: from the oldest
        put(s, wRaise, mine); put(s, wLeft, get(s, wWaiters))
        var first = true
        while true {
            var woken: UInt64 = 0, last: UInt64 = 0, n = 0
            while n < looks, get(s, wLeft) != 0, get(s, wBits) != 0 {
                var t = get(s, wAt)
                if t == 0 || Thread.seenRaise(t) == mine { t = ThreadList.first(list(s)) }        // the end, or those that came since: round to the first
                put(s, wAt, ThreadList.next(t)); put(s, wLeft, get(s, wLeft) - 1); Thread.setSeenRaise(t, mine)
                let take = get(s, wBits) & Thread.waitMask(t)
                if take != 0 {
                    put(s, wBits, get(s, wBits) & ~take)
                    Crucible.setResult(Thread.registers(t), 0, 0); Crucible.setResult(Thread.registers(t), 1, take)
                    ThreadList.remove(list(s), t); put(s, wWaiters, get(s, wWaiters) - 1)
                    if last == 0 { woken = t } else { Thread.setCallNext(last, t) }                // collected; woken after the lock drops
                    last = t
                }
                n += 1
            }
            if get(s, wBits) == 0 { put(s, wLeft, 0) }                                            // nothing left to give
            let done = get(s, wLeft) == 0
            unlock(s)
            if first { WaitSets.told(told); first = false }
            while woken != 0 { let n = Thread.callNext(woken); Thread.setCallNext(woken, 0); _ = Scheduler.wake(woken, handOver: hands); woken = n }
            if done { return }
            lock(s)
            if get(s, wRaise) != mine { unlock(s); return }                                       // a later raise has the walk
        }
    }

    /// Clears `bits` (a Line takes its bit back when it is acknowledged).
    static func clear(_ s: UInt64, _ bits: UInt64) { lock(s); put(s, wBits, get(s, wBits) & ~bits); unlock(s) }

    /// Takes the bits of `mask`, or sleeps (`block`) or says WouldBlock.
    static func wait(_ s: UInt64, index: UInt64, generation: UInt64, mask: UInt64, deadline: UInt64, me: UInt64, core: Int) -> IpcOutcome {
        guard mask != 0 else { return .result(status: .invalid, r1: 0, r2: 0, r3: 0, r4: 0) }
        lock(s)
        let take = get(s, wBits) & mask
        if take != 0 { put(s, wBits, get(s, wBits) & ~take); unlock(s); return .result(status: .ok, r1: take, r2: 0, r3: 0, r4: 0) }
        let now = Crucible.nanoseconds()
        guard deadline == 0 || deadline > now else { unlock(s); return .result(status: deadline == 1 ? .wouldBlock : .timedOut, r1: 0, r2: 0, r3: 0, r4: 0) }
        if deadline != 0 { Deadlines.add(core, me, deadline: deadline, kind: .signal, index: index, generation: generation) }
        Thread.setWaitMask(me, mask); Thread.setSeenRaise(me, get(s, wRaise))
        ThreadList.push(list(s), me); put(s, wWaiters, get(s, wWaiters) + 1)
        Thread.setWaitObject(me, kind: .signal, index: index, generation: generation)
        Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)
        let ends = Thread.killed(me) && takeOut(s, me)                                       // killed as it went to sleep: out again (ThreadKill.swift)
        unlock(s)
        if ends { _ = Scheduler.wake(me) }
        return .blocked
    }

    /// Takes `t` out of the waiters. `true` if it was there (and, given `serial`, still in that wait: Thread.waitSerial).
    static func cancel(_ s: UInt64, _ t: UInt64, serial: UInt64? = nil) -> Bool {
        lock(s); defer { unlock(s) }
        if let serial, Thread.waitSerial(t) != serial { return false }
        return takeOut(s, t)
    }
    private static func takeOut(_ s: UInt64, _ t: UInt64) -> Bool {
        guard ThreadList.holds(list(s), t) else { return false }
        if get(s, wAt) == t { put(s, wAt, ThreadList.next(t)) }
        if get(s, wLeft) != 0, Thread.seenRaise(t) != get(s, wRaise) { put(s, wLeft, get(s, wLeft) - 1) }
        ThreadList.remove(list(s), t); put(s, wWaiters, get(s, wWaiters) - 1)
        return true
    }

    /// Part 2 of the signal's destroy: every waiter fails `Revoked`.
    static func close(_ s: UInt64) {
        lock(s)
        let told = WaitSets.sourceEnds(s)
        unlock(s)
        WaitSets.told(told)
        while true {                                                                         // no lock: no pin is left, as at an endpoint's end (Ipc.close)
            let t = ThreadList.pop(list(s))
            if t == 0 { break }
            Crucible.setResult(Thread.registers(t), 0, UInt64(Status.revoked.rawValue)); _ = Scheduler.wake(t)
        }
        FrameTable.free(s)
    }
}
