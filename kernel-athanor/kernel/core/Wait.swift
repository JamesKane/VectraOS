// [BM] addr_wait and addr_wake (design 03 §4), for private words: the key is (domain, address). A thread sleeps only if the word still
// holds what it expected, and the check and the queuing are one step under the wait lock, so a wake that follows the word's change
// cannot be lost. The waiting threads themselves are the entries, so a wait is never refused for want of a record: a tree for each of 64 hashes of the
// key, by address and domain, oldest first among those of one key (ThreadTree.swift), the address in the thread's word 153 (0: in no tree). A wait, a
// timeout and a kill hold a tree's lock for a search of it; a wake drops it after every `batch` threads it takes (07 §5.2: the wait queue's lock, after
// the domain's and the thread's, before a core's). Each waiter has a turn, counted up in its tree, and a wake takes only those that were there as it
// began: one that waits again meanwhile is not woken twice by it, and it ends. Not yet: `owner` (priority lending, with Endpoint) and shared words
// (memory object, offset).
//
// Frame: 8 words (a cache line) a tree: word 0 its lock, 1 the top thread, 2 the next turn, 3 how many.

enum WaitResult { case blocked, changed, invalid, timedOut }

enum Wait {
    static let lists: UInt64 = 64, batch: UInt64 = 32
    private static var tree: ThreadTree { ThreadTree.byAddress }
    nonisolated(unsafe) private static var table: UInt64 = 0
    private static let wLock: UInt64 = 0, wTop: UInt64 = 1, wTurn: UInt64 = 2, wCount: UInt64 = 3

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

    /// The tree of (domain, address): the top bits of a Fibonacci hash of both.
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

    /// Takes `t` out of its tree. `true` if it was in one (and, given `serial`, still in that wait: Thread.waitSerial).
    static func cancel(_ t: UInt64, serial: UInt64? = nil) -> Bool {
        while true {
            let address = Thread.waitAddress(t)
            guard address != 0 else { return false }                                       // woken already
            let l = list(Thread.domain(t), address)
            lock(l); defer { unlock(l) }
            if Thread.waitAddress(t) != address { continue }                                // woken meanwhile, and perhaps waiting at another
            if let serial, Thread.waitSerial(t) != serial { return false }
            unlink(l, t)
            return true
        }
    }
    private static func unlink(_ l: UInt64, _ t: UInt64) {
        tree.remove(l + wTop * 8, t)
        put(l, wCount, get(l, wCount) - 1); Thread.setWaitAddress(t, 0)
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
        Thread.setWaitAddress(thread, address); Thread.setWaitTurn(thread, get(l, wTurn)); put(l, wTurn, get(l, wTurn) + 1)
        tree.insert(l + wTop * 8, thread, (address, domain)); put(l, wCount, get(l, wCount) + 1)
        Thread.setBlockedOn(thread, address | 1 << 62)                                       // what it waits on (10 section 6.1)
        Thread.setWaitObject(thread, kind: .address, index: 0, generation: 0)
        Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)                        // under the lock: a wake that follows finds it blocked
        let ends = Thread.killed(thread)                                                    // killed as it went to sleep: out again
        if ends { unlink(l, thread) }
        unlock(l)
        if ends { _ = Scheduler.wake(thread) }
        return .blocked
    }

    /// Wakes up to `count` threads waiting on (domain, address), oldest first. How many.
    static func wake(domain: UInt64, address: UInt64, count: UInt64) -> UInt64 {
        let l = list(domain, address)
        var woken: UInt64 = 0
        lock(l)
        let end = get(l, wTurn)                                                                  // those that come after this are not this wake's
        while true {
            var first: UInt64 = 0, last: UInt64 = 0, taken: UInt64 = 0
            var t = tree.lowest(l + wTop * 8, (address, domain))
            while t != 0, taken < batch, woken < count, tree.key(t) == (address, domain), Thread.waitTurn(t) < end {
                let next = tree.next(t)
                unlink(l, t)
                Thread.setCallNext(t, 0)
                if last == 0 { first = t } else { Thread.setCallNext(last, t) }                // collected; woken after the lock drops
                last = t; taken += 1; woken += 1; t = next
            }
            unlock(l)
            while first != 0 { let n = Thread.callNext(first); Thread.setCallNext(first, 0); _ = Scheduler.wake(first); first = n }
            if taken < batch || woken == count { return woken }
            lock(l)
        }
    }
}
