// [BM] addr_wait and addr_wake (design 03 §4), for private words: the key is (domain, address). A thread sleeps only if the word still
// holds what it expected, and the check and the queuing are one step under the wait lock, so a wake that follows the word's change
// cannot be lost. The waiting threads themselves are the entries, so a wait is never refused for want of a record: a list for each of 64 hashes of the
// key, linked through their records (`callNext`, as a signal's waiters), oldest first, the address in the thread's word 153 (0: in no list). A list's
// lock covers a walk of it, which the thread arena caps (ArenaSizes: 2043 threads; 07 §5.2: the wait queue's lock, after the domain's and the
// thread's, before a core's). Not yet: `owner` (priority lending, with Endpoint) and shared words (memory object, offset).
//
// Frame: 8 words (a cache line) a list: word 0 its lock, 1 the first waiter, 2 the last, 3 how many.

enum WaitResult { case blocked, changed, invalid, timedOut }

enum Wait {
    static let lists: UInt64 = 64
    nonisolated(unsafe) private static var table: UInt64 = 0
    private static let wLock: UInt64 = 0, wFirst: UInt64 = 1, wLast: UInt64 = 2, wCount: UInt64 = 3

    static func boot() -> Bool {
        guard let t = FrameTable.alloc() else { return false }
        unsafe table = t
        return true
    }
    static func shutdown() { FrameTable.free(unsafe table); unsafe table = 0 }
    static var waiting: UInt64 {
        var n: UInt64 = 0, i: UInt64 = 0
        while i < lists { n += get(unsafe table + i * 64, wCount); i += 1 }
        return n
    }

    /// The list of (domain, address): the top bits of a Fibonacci hash of both.
    private static func list(_ domain: UInt64, _ address: UInt64) -> UInt64 { unsafe table + ((domain >> 12 ^ address >> 2) &* 0x9e37_79b9_7f4a_7c15) >> 58 * 64 }
    private static func lock(_ l: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(l + wLock * 8)) }
    private static func unlock(_ l: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(l + wLock * 8)) }
    private static func get(_ l: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(l + w * 8) }
    private static func put(_ l: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(l + w * 8, v) }

    /// The 32-bit word at `address` in `domain`, filling the page first if it is not there yet. `nil`: no memory is mapped there.
    private static func load(_ domain: UInt64, _ address: UInt64) -> UInt64? {
        var word: UInt64 = 0
        guard Domain.withPage(domain, address, want: .read, { pa in word = Crucible.readWord(pa & ~7) >> ((pa & 4) * 8) & 0xffff_ffff }) else { return nil }
        return word
    }

    /// Takes `t` out of its list. `true` if it was in one (and, given `serial`, still in that wait: Thread.waitSerial).
    static func cancel(_ t: UInt64, serial: UInt64? = nil) -> Bool {
        while true {
            let address = Thread.waitAddress(t)
            guard address != 0 else { return false }                                       // woken already
            let l = list(Thread.domain(t), address)
            lock(l); defer { unlock(l) }
            if Thread.waitAddress(t) != address { continue }                                // woken meanwhile, and perhaps waiting at another
            if let serial, Thread.waitSerial(t) != serial { return false }
            return takeOut(l, t)
        }
    }
    private static func takeOut(_ l: UInt64, _ t: UInt64) -> Bool {
        var prev: UInt64 = 0, n = get(l, wFirst)
        while n != 0 {
            if n == t { unlink(l, t, after: prev); return true }
            prev = n; n = Thread.callNext(n)
        }
        return false
    }
    private static func unlink(_ l: UInt64, _ t: UInt64, after prev: UInt64) {
        let next = Thread.callNext(t)
        if prev == 0 { put(l, wFirst, next) } else { Thread.setCallNext(prev, next) }
        if next == 0 { put(l, wLast, prev) }
        put(l, wCount, get(l, wCount) - 1); Thread.setCallNext(t, 0); Thread.setWaitAddress(t, 0)
    }

    /// `thread` (running on `core`, its registers already saved) waits on `address` if the word holds `expected`. `.blocked`: it has
    /// left the core and sleeps until a wake. `.changed`: the word was not `expected`. `.invalid`: an address nothing maps.
    static func wait(domain: UInt64, address: UInt64, expected: UInt64, deadline: UInt64 = 0, thread: UInt64, core: Int) -> WaitResult {
        guard address & 3 == 0, load(domain, address) != nil else { return .invalid }         // fill first, outside the wait lock
        let l = list(domain, address)
        lock(l)
        guard let v = load(domain, address) else { unlock(l); return .invalid }               // a page that went away meanwhile
        if v != expected & 0xffff_ffff { unlock(l); return .changed }
        if deadline != 0 {
            guard deadline > Crucible.nanoseconds() else { unlock(l); return .timedOut }
            Deadlines.add(core, thread, deadline: deadline, kind: .address, index: 0, generation: 0)
        }
        Thread.setCallNext(thread, 0); Thread.setWaitAddress(thread, address)
        if get(l, wLast) == 0 { put(l, wFirst, thread) } else { Thread.setCallNext(get(l, wLast), thread) }
        put(l, wLast, thread); put(l, wCount, get(l, wCount) + 1)
        Thread.setBlockedOn(thread, address | 1 << 62)                                       // what it waits on (10 section 6.1)
        Thread.setWaitObject(thread, kind: .address, index: 0, generation: 0)
        Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)                        // under the lock: a wake that follows finds it blocked
        let ends = Thread.killed(thread) && takeOut(l, thread)                               // killed as it went to sleep: out again
        unlock(l)
        if ends { _ = Scheduler.wake(thread) }
        return .blocked
    }

    /// Wakes up to `count` threads waiting on (domain, address), oldest first. How many.
    static func wake(domain: UInt64, address: UInt64, count: UInt64) -> UInt64 {
        let l = list(domain, address)
        var woken: UInt64 = 0, prev: UInt64 = 0, first: UInt64 = 0, last: UInt64 = 0
        lock(l)
        var t = get(l, wFirst)
        while t != 0, woken < count {
            let next = Thread.callNext(t)
            if Thread.waitAddress(t) == address, Thread.domain(t) == domain {
                unlink(l, t, after: prev)
                if last == 0 { first = t } else { Thread.setCallNext(last, t) }                // collected; woken after the lock drops
                last = t; woken += 1
            } else { prev = t }
            t = next
        }
        unlock(l)
        while first != 0 { let n = Thread.callNext(first); Thread.setCallNext(first, 0); _ = Scheduler.wake(first); first = n }
        return woken
    }
}
