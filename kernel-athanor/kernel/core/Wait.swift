// [BM] addr_wait and addr_wake (design 03 §4), for private words: the key is (domain, address). A thread sleeps only if the word still
// holds what it expected, and the check and the queuing are one step under the wait lock, so a wake that follows the word's change
// cannot be lost. The records are a bounded pool in one frame (127); the lock is the one lock of this table (07 §5.2: the wait
// queue's lock, after the domain's and the thread's, before a core's). Not yet: a deadline (a timer queue per core), `owner` (priority
// lending, with Endpoint), shared words (memory object, offset), and a woken-in-steps `addr_wake` for large counts.
//
// Frame: word 0 the lock, 1 the first waiter record (a record index + 1, 0 none), 2 the last, 3 the free list, 4 waiting; records of
// 4 words from word 8: thread, domain, address, next.

enum WaitResult { case blocked, changed, invalid, timedOut }

enum Wait {
    static let capacity: UInt64 = 127
    nonisolated(unsafe) private static var table: UInt64 = 0
    private static let wLock: UInt64 = 0, wFirst: UInt64 = 1, wLast: UInt64 = 2, wFree: UInt64 = 3, wWaiting: UInt64 = 4, wRecords: UInt64 = 8

    static func boot() -> Bool {
        guard let t = FrameTable.alloc() else { return false }
        var i: UInt64 = 0
        while i < capacity {                                    // the free list through every record
            Crucible.writeWord(t + (wRecords + i * 4 + 3) * 8, i + 1 < capacity ? i + 2 : 0)
            i += 1
        }
        Crucible.writeWord(t + wFree * 8, 1)
        unsafe table = t
        return true
    }
    static func shutdown() { FrameTable.free(unsafe table); unsafe table = 0 }
    static var waiting: UInt64 { Crucible.readWord(unsafe table + wWaiting * 8) }

    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(unsafe table + wLock * 8)) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(unsafe table + wLock * 8)) }
    private static func rec(_ n: UInt64) -> UInt64 { unsafe table + (wRecords + (n - 1) * 4) * 8 }           // n is an index + 1
    private static func get(_ w: UInt64) -> UInt64 { Crucible.readWord(unsafe table + w * 8) }
    private static func put(_ w: UInt64, _ v: UInt64) { Crucible.writeWord(unsafe table + w * 8, v) }

    /// The 32-bit word at `address` in `domain`, filling the page first if it is not there yet. `nil`: nothing is mapped there.
    private static func load(_ domain: UInt64, _ address: UInt64) -> UInt64? {
        if Crucible.translate(Domain.root(domain), address) == nil, !Domain.fault(domain, address & ~4095, want: .read) { return nil }
        guard let t = Crucible.translate(Domain.root(domain), address) else { return nil }
        return Crucible.readWord(t.pa & ~7) >> ((t.pa & 4) * 8) & 0xffff_ffff
    }

    /// Takes `t` out of the wait table. `true` if it was there (and, given `serial`, still in that wait: Thread.waitSerial).
    static func cancel(_ t: UInt64, serial: UInt64? = nil) -> Bool {
        lock(); defer { unlock() }
        if let serial, Thread.waitSerial(t) != serial { return false }
        return takeOut(t)
    }
    private static func takeOut(_ t: UInt64) -> Bool {
        var prev: UInt64 = 0, n = get(wFirst)
        while n != 0 {
            let next = Crucible.readWord(rec(n) + 24)
            if Crucible.readWord(rec(n)) == t {
                if prev == 0 { put(wFirst, next) } else { Crucible.writeWord(rec(prev) + 24, next) }
                if next == 0 { put(wLast, prev) }
                Crucible.writeWord(rec(n) + 24, get(wFree)); put(wFree, n); put(wWaiting, get(wWaiting) - 1)
                return true
            }
            prev = n; n = next
        }
        return false
    }

    /// `thread` (running on `core`, its registers already saved) waits on `address` if the word holds `expected`. `.blocked`: it has
    /// left the core and sleeps until a wake. `.changed`: the word was not `expected`. `.invalid`: an address nothing maps, or no record.
    static func wait(domain: UInt64, address: UInt64, expected: UInt64, deadline: UInt64 = 0, thread: UInt64, core: Int) -> WaitResult {
        guard address & 3 == 0, load(domain, address) != nil else { return .invalid }         // fill first, outside the wait lock
        lock()
        guard let v = load(domain, address) else { unlock(); return .invalid }                // a page that went away meanwhile
        if v != expected & 0xffff_ffff { unlock(); return .changed }
        let n = get(wFree)
        guard n != 0 else { unlock(); return .invalid }
        if deadline != 0 {
            guard deadline > Crucible.nanoseconds() else { unlock(); return .timedOut }
            Deadlines.add(core, thread, deadline: deadline, kind: .address, index: 0, generation: 0)
        }
        put(wFree, Crucible.readWord(rec(n) + 3 * 8))
        Crucible.writeWord(rec(n), thread); Crucible.writeWord(rec(n) + 8, domain); Crucible.writeWord(rec(n) + 16, address); Crucible.writeWord(rec(n) + 24, 0)
        if get(wLast) == 0 { put(wFirst, n) } else { Crucible.writeWord(rec(get(wLast)) + 24, n) }
        put(wLast, n); put(wWaiting, get(wWaiting) + 1)
        Thread.setBlockedOn(thread, address | 1 << 62)                                       // what it waits on (10 section 6.1)
        Thread.setWaitObject(thread, kind: .address, index: 0, generation: 0)
        Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)                        // under the lock: a wake that follows finds it blocked
        let ends = Thread.killed(thread) && takeOut(thread)                                  // killed as it went to sleep: out again
        unlock()
        if ends { _ = Scheduler.wake(thread) }
        return .blocked
    }

    /// Wakes up to `count` threads waiting on (domain, address), oldest first. How many.
    static func wake(domain: UInt64, address: UInt64, count: UInt64) -> UInt64 {
        lock()
        var woken: UInt64 = 0
        var prev: UInt64 = 0, n = get(wFirst)
        while n != 0, woken < count {
            let next = Crucible.readWord(rec(n) + 3 * 8)
            if Crucible.readWord(rec(n) + 8) == domain, Crucible.readWord(rec(n) + 16) == address {
                if prev == 0 { put(wFirst, next) } else { Crucible.writeWord(rec(prev) + 24, next) }
                if get(wLast) == n { put(wLast, prev) }
                let t = Crucible.readWord(rec(n))
                Crucible.writeWord(rec(n) + 24, get(wFree)); put(wFree, n)
                put(wWaiting, get(wWaiting) - 1)
                _ = Scheduler.wake(t)
                woken += 1
            } else { prev = n }
            n = next
        }
        unlock()
        return woken
    }
}
