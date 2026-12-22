// [BM] Signal, bit mode (design 03 §3): 64 sticky bits. `signal_raise` ORs bits in; `signal_wait(mask)` takes the bits of `mask` that are
// set (clearing them) or sleeps until a raise sets one. A raise that wakes a waiter hands it the bits and clears them in the same step,
// under the signal's lock, so two waiters never share one raise and a raise is never lost. Not yet: timeline mode, poison, watchers
// (Wait_Set), a deadline (needs the per-core timer queue, slice 5f).
//
// Record (one frame): word 0 lock, 1 bits, 2 first waiter, 3 last waiter (thread records, linked by `callNext`), 4 waiters.
// A waiter's mask is in its record (`Thread.waitMask`).

enum Signals {
    static let raiseRight = Rights.raise, waitRight = Rights.waitFor
    private static let wLock: UInt64 = 0, wBits: UInt64 = 1, wFirst: UInt64 = 2, wLast: UInt64 = 3, wWaiters: UInt64 = 4

    static func create() -> UInt64? { FrameTable.alloc() }
    private static func lock(_ s: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(s + wLock * 8)) }
    private static func unlock(_ s: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(s + wLock * 8)) }
    private static func get(_ s: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(s + w * 8) }
    private static func put(_ s: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(s + w * 8, v) }
    static func bits(_ s: UInt64) -> UInt64 { get(s, wBits) }
    static func lockRecord(_ s: UInt64) { lock(s) }
    static func unlockRecord(_ s: UInt64) { unlock(s) }
    static func waiters(_ s: UInt64) -> UInt64 { get(s, wWaiters) }

    /// ORs `raised` in and wakes every waiter whose mask now has a bit set, giving it those bits.
    static func raise(_ s: UInt64, _ raised: UInt64) {
        var woken: UInt64 = 0
        lock(s)
        put(s, wBits, get(s, wBits) | raised)
        let told = WaitSets.post(s, bits: raised)
        var prev: UInt64 = 0, t = get(s, wFirst)
        while t != 0 {
            let next = Thread.callNext(t)
            let take = get(s, wBits) & Thread.waitMask(t)
            if take != 0 {
                put(s, wBits, get(s, wBits) & ~take)
                Crucible.setResult(Thread.registers(t), 0, 0); Crucible.setResult(Thread.registers(t), 1, take)
                if prev == 0 { put(s, wFirst, next) } else { Thread.setCallNext(prev, next) }
                if next == 0 { put(s, wLast, prev) }
                put(s, wWaiters, get(s, wWaiters) - 1)
                Thread.setCallNext(t, woken); woken = t                                   // collected; woken after the lock drops
            } else { prev = t }
            t = next
        }
        unlock(s)
        WaitSets.told(told)
        while woken != 0 { let n = Thread.callNext(woken); Thread.setCallNext(woken, 0); _ = Scheduler.wake(woken); woken = n }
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
        Thread.setWaitMask(me, mask)
        Thread.setCallNext(me, 0)
        if get(s, wLast) == 0 { put(s, wFirst, me) } else { Thread.setCallNext(get(s, wLast), me) }
        put(s, wLast, me); put(s, wWaiters, get(s, wWaiters) + 1)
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
        var prev: UInt64 = 0, w = get(s, wFirst)
        while w != 0 {
            let next = Thread.callNext(w)
            if w == t {
                if prev == 0 { put(s, wFirst, next) } else { Thread.setCallNext(prev, next) }
                if next == 0 { put(s, wLast, prev) }
                put(s, wWaiters, get(s, wWaiters) - 1); Thread.setCallNext(t, 0)
                return true
            }
            prev = w; w = next
        }
        return false
    }

    /// Part 2 of the signal's destroy: every waiter fails `Revoked`.
    static func close(_ s: UInt64) {
        lock(s)
        var t = get(s, wFirst)
        put(s, wFirst, 0); put(s, wLast, 0); put(s, wWaiters, 0)
        let told = WaitSets.sourceEnds(s)
        unlock(s)
        WaitSets.told(told)
        while t != 0 {
            let n = Thread.callNext(t); Thread.setCallNext(t, 0)
            Crucible.setResult(Thread.registers(t), 0, UInt64(Status.revoked.rawValue)); _ = Scheduler.wake(t)
            t = n
        }
        FrameTable.free(s)
    }
}
