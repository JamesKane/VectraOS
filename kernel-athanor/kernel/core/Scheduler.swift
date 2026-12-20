// [BM] The per-core run queues (design 06 §4): each core has its own record (a frame) with a lock, a 256-level queue and the thread it
// runs. There is no global lock. A wake places a thread on a core's queue under THAT core's lock and kicks the core if it must look
// (idle, or running something less important); cores' locks are taken one at a time, never nested, so there is no order to break.
// (The design's mailbox is a way to spare the waker the target's lock; this slice takes the lock, which is the simpler thing that
// is sound, and the mailbox can replace it without changing a caller.)
//
// Core record words: 0 lock (alone in its line), 8..11 bitmap of non-empty levels, 12 the running thread, 13 queued threads, 14 idle,
// 15 ticks run, 16 switches; 64..319 each level's first thread (circular lists through the threads' next and prev).

enum Scheduler {
    private static let wLock: UInt64 = 0, wBitmap: UInt64 = 8, wCurrent: UInt64 = 12, wQueued: UInt64 = 13, wIdle: UInt64 = 14
    private static let wTicks: UInt64 = 15, wSwitches: UInt64 = 16, wHeads: UInt64 = 64
    nonisolated(unsafe) fileprivate static var cores: UInt64 = 0           // the frame of core records' addresses
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var spread: UInt64 = 0

    /// One record per core. `false` if a frame is missing.
    static func boot(cores n: Int) -> Bool {
        guard n > 0, n <= 512, let table = FrameTable.alloc() else { return false }
        var i = 0
        while i < n {
            guard let rec = FrameTable.alloc() else { return false }
            Crucible.writeWord(rec + wIdle * 8, 1)
            Crucible.writeWord(table + UInt64(i) * 8, rec)
            i += 1
        }
        unsafe cores = table; unsafe count = n; unsafe spread = 0
        return true
    }
    static var coreCount: Int { unsafe count }
    static func rec(_ core: Int) -> UInt64 { Crucible.readWord(unsafe cores + UInt64(core) * 8) }
    private static func lock(_ r: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(r + wLock * 8)) }
    private static func unlock(_ r: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(r + wLock * 8)) }
    private static func head(_ r: UInt64, _ level: UInt64) -> UInt64 { Crucible.readWord(r + (wHeads + level) * 8) }
    private static func setHead(_ r: UInt64, _ level: UInt64, _ t: UInt64) { Crucible.writeWord(r + (wHeads + level) * 8, t) }
    private static func bit(_ r: UInt64, _ level: UInt64) -> Bool { Crucible.readWord(r + (wBitmap + level >> 6) * 8) >> (level & 63) & 1 != 0 }
    private static func setBit(_ r: UInt64, _ level: UInt64, _ on: Bool) {
        let a = r + (wBitmap + level >> 6) * 8
        let m = UInt64(1) << (level & 63)
        Crucible.writeWord(a, on ? Crucible.readWord(a) | m : Crucible.readWord(a) & ~m)
    }

    static func current(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wCurrent * 8) }
    static func queued(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wQueued * 8) }
    static func switches(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wSwitches * 8) }
    static func isIdle(_ core: Int) -> Bool { Crucible.readWord(rec(core) + wIdle * 8) != 0 }

    private static func level(_ t: UInt64) -> UInt64 { SchedContext.priority(Thread.sched(t)) }

    /// Appends `t` to its level's list (under the core's lock).
    private static func link(_ r: UInt64, _ t: UInt64) {
        let l = level(t), h = head(r, l)
        if h == 0 { Thread.setNext(t, t); Thread.setPrev(t, t); setHead(r, l, t); setBit(r, l, true) }
        else {
            let last = Thread.prev(h)
            Thread.setNext(last, t); Thread.setPrev(t, last); Thread.setNext(t, h); Thread.setPrev(h, t)
        }
        Crucible.writeWord(r + wQueued * 8, Crucible.readWord(r + wQueued * 8) + 1)
    }
    private static func unlinkFirst(_ r: UInt64, _ l: UInt64) -> UInt64 {
        let t = head(r, l)
        if Thread.next(t) == t { setHead(r, l, 0); setBit(r, l, false) }
        else {
            let n = Thread.next(t), p = Thread.prev(t)
            Thread.setNext(p, n); Thread.setPrev(n, p); setHead(r, l, n)
        }
        Crucible.writeWord(r + wQueued * 8, Crucible.readWord(r + wQueued * 8) - 1)
        Thread.setNext(t, 0); Thread.setPrev(t, 0)
        return t
    }
    private static func highest(_ r: UInt64) -> UInt64? {
        var w: UInt64 = 3
        while true {
            let v = Crucible.readWord(r + (wBitmap + w) * 8)
            if v != 0 { return w * 64 + UInt64(63 - v.leadingZeroBitCount) }
            if w == 0 { return nil }
            w -= 1
        }
    }

    /// Where a thread should go: its last core while that is idle, else the core with the fewest queued threads (this core first).
    static func place(_ t: UInt64) -> Int {
        let last = Thread.lastCore(t)
        if last < coreCount, isIdle(last), queued(last) == 0 { return last }
        var best = Crucible.currentCore < coreCount ? Crucible.currentCore : 0
        var c = 0
        while c < coreCount { if queued(c) + (isIdle(c) ? 0 : 1) < queued(best) + (isIdle(best) ? 0 : 1) { best = c }; c += 1 }
        return best
    }

    /// Makes `t` runnable on `core` (a new thread, or a woken one). Kicks `core` if it is another one and idle or running less.
    static func enqueue(_ t: UInt64, on core: Int) {
        let r = rec(core)
        lock(r)
        Thread.setState(t, .ready); Thread.setLastCore(t, core)
        link(r, t)
        let cur = Crucible.readWord(r + wCurrent * 8)
        let needsLook = Crucible.readWord(r + wIdle * 8) != 0 || (cur != 0 && level(cur) < level(t))
        unlock(r)
        if needsLook && core != Crucible.currentCore { Crucible.kick(core) }
    }

    /// thread_start: places and queues a created thread.
    static func start(_ t: UInt64) -> Bool {
        guard Thread.state(t) == .created else { return false }
        enqueue(t, on: place(t))
        return true
    }

    /// The core picks what to run: the head of its highest non-empty level, with a fresh slice (the context's `beginRun`; a throttled
    /// thread is parked off the queue as blocked until the refill). `nil`: nothing to run, the core goes idle.
    static func pickNext(_ core: Int) -> UInt64? {
        let r = rec(core)
        lock(r)
        while let l = highest(r) {
            let t = unlinkFirst(r, l)
            if Thread.killed(t) {                                                         // ended by a kill while it waited its turn: never runs
                Thread.setState(t, .exited); unlock(r)
                Crucible.activateBoot(); Threads.ended(t)
                lock(r); continue
            }
            if Thread.stopCount(t) > 0 {                                                  // a debugger holds it: parked until the last resume
                Thread.setState(t, .blocked); Thread.setBlockedOn(t, parked)
                continue
            }
            let now = Crucible.nanoseconds()
            var granted = SchedContext.beginRun(Thread.sched(t), now: now)
            if granted == nil {                                                           // throttled: it waits for the refill on a deadline
                Thread.setState(t, .blocked); Thread.setBlockedOn(t, throttled)
                if Deadlines.add(core, t, deadline: SchedContext.refillTime(Thread.sched(t)), kind: .throttle, index: 0, generation: 0) { continue }
                Thread.setBlockedOn(t, 0); SchedContext.overran(Thread.sched(t)); granted = 1   // no room to wait: one tick, counted as an overrun
            }
            guard let slice = granted else { continue }
            Thread.setState(t, .running); Thread.setSlice(t, slice)
            Crucible.writeWord(r + wCurrent * 8, t); Crucible.writeWord(r + wIdle * 8, 0)
            Crucible.writeWord(r + wSwitches * 8, Crucible.readWord(r + wSwitches * 8) + 1)
            unlock(r)
            return t
        }
        Crucible.writeWord(r + wCurrent * 8, 0); Crucible.writeWord(r + wIdle * 8, 1)
        unlock(r)
        return nil
    }
    static let throttled: UInt64 = 1 << 63                       // blockedOn: waiting for a budget refill, not on an object
    static let parked: UInt64 = 1 << 62                          // blockedOn: held by a debugger's stop (core/Debug.swift)

    /// The running thread leaves the core: `ticks` of its slice were used. It goes back on the queue (`requeue`), blocks, or exits.
    static func leave(_ core: Int, requeue: Bool, as end: ThreadState = .blocked, ticks: UInt64) {
        let r = rec(core)
        lock(r)
        let t = Crucible.readWord(r + wCurrent * 8)
        Crucible.writeWord(r + wCurrent * 8, 0)
        Crucible.writeWord(r + wTicks * 8, Crucible.readWord(r + wTicks * 8) + ticks)
        if t != 0, !requeue { Thread.setState(t, end) }           // under the lock, so a wake that follows sees it
        unlock(r)
        guard t != 0 else { return }
        if end != .exited { Crucible.saveFP(Thread.fpArea(t)) }                           // the registers are still the thread's: the kernel uses none
        SchedContext.endRun(Thread.sched(t), slice: Thread.slice(t), used: ticks)
        if requeue { enqueue(t, on: core) }
    }

    /// Wakes a blocked thread: it queues where `place` says. Anything else is refused (`false`): a wake never makes a thread run twice.
    static func wake(_ t: UInt64) -> Bool {
        guard Thread.state(t) == .blocked else { return false }
        Deadlines.remove(t)
        Thread.setBlockedOn(t, 0)
        enqueue(t, on: place(t))
        return true
    }

    /// The refill released a throttled thread: the same as a wake, for threads parked by `pickNext`.
    static func releaseThrottled(_ t: UInt64) -> Bool {
        guard Thread.state(t) == .blocked, Thread.blockedOn(t) == throttled else { return false }
        return wake(t)
    }
}

extension Scheduler {
    /// Gives the core records back (test teardown).
    static func shutdown() {
        var i = 0
        while i < coreCount { FrameTable.free(rec(i)); i += 1 }
        FrameTable.free(unsafe cores)
    }
}
