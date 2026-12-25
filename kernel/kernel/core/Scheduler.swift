// [BM] The per-core run queues (design 06 §4): each core has its own record (a frame) with a lock, a 256-level queue and the thread it
// runs. There is no global lock. A wake places a thread on a core's queue under THAT core's lock and kicks the core if it must look
// (idle, or running something less important); cores' locks are taken one at a time, never nested, so there is no order to break.
// (The design's mailbox is a way to spare the waker the target's lock; this slice takes the lock, which is the simpler thing that
// is sound, and the mailbox can replace it without changing a caller.) Priorities are per core (owner, 2026-12-20): a core runs its own
// highest, and a wake that outranks what its target core runs kicks that core (`Cause.kick`), which switches at once. A core whose queue
// is empty steals from the busiest core (`steal`), one lock at a time. Where some cores are small, slow ones (`Crucible.isSlowCore`), a thread
// goes to a fast one of those equally loaded, and one of a real-time context (`SchedKind.fixed`) to a fast one always: a slow core that
// has one, since its context has just become real-time, gives it up at the end of its slice. A thread is queued by whoever wins its claim (Thread.claim).
//
// Core record words: 0 lock (alone in its line), 8..11 bitmap of non-empty levels, 12 the running thread, 13 queued threads, 14 idle,
// 15 ticks run, 16 switches, 17 threads stolen from it, 18 whether it is a slow core, 19 the level it runs, plus one (0: nothing), 20 the thread handed the rest of the slice (0: none; bit 0: by a notice),
// 21 whether the running thread goes on with the slice before it, 22 threads handed one, 23 when it picked the thread it runs; 64..319 each level's first thread (circular lists through the threads' next and prev).

import Synchronization

/// Whether a wake hands the core over (`Scheduler.wake`).
enum Hands { case no, notice, turn }

enum Scheduler {
    private static let wLock: UInt64 = 0, wBitmap: UInt64 = 8, wCurrent: UInt64 = 12, wQueued: UInt64 = 13, wIdle: UInt64 = 14
    private static let wTicks: UInt64 = 15, wSwitches: UInt64 = 16, wSteals: UInt64 = 17, wSlow: UInt64 = 18, wRuns: UInt64 = 19, wHeads: UInt64 = 64
    private static let wFront: UInt64 = 20, wCarries: UInt64 = 21, wHandovers: UInt64 = 22, wPicked: UInt64 = 23
    nonisolated(unsafe) fileprivate static var cores: UInt64 = 0           // the frame of core records' addresses
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var spread: UInt64 = 0
    /// How many cores are marked idle, in the last line of the frame of records' addresses: what a wake reads before it looks at each core's record.
    /// It is written only as a core goes idle and as it finds work. A core marks itself and counts itself in BEFORE it looks for work elsewhere, and who
    /// queues a thread reads this AFTER it is linked, each past a full barrier: so a 0 says that every core still looks at the queues after this.
    static var idleCores: UInt64 { unsafe NativeWorld.load(Crucible.pointer(idleCount), .seqCst) }
    private static var idleCount: UInt64 { unsafe cores + 504 * 8 }
    /// Only the core itself writes its mark, so nobody can come between the look and the store. The mark is stored before the count goes up: who reads
    /// a count with this core in it finds the mark.
    private static func markIdle(_ r: UInt64) {
        if Crucible.readWord(r + wIdle * 8) != 0 { return }                               // marked before: who queues a thread kicks it
        Crucible.writeWord(r + wIdle * 8, 1)
        _ = unsafe NativeWorld.fetchAdd(Crucible.pointer(idleCount), 1, .seqCst)
        atomicMemoryFence(ordering: .sequentiallyConsistent)                              // it looks at the queues after this, with plain loads
    }
    private static func markBusy(_ r: UInt64) {
        if Crucible.readWord(r + wIdle * 8) != 0 { Crucible.writeWord(r + wIdle * 8, 0); _ = unsafe NativeWorld.fetchAdd(Crucible.pointer(idleCount), ~0, .seqCst) }
    }

    /// One record per core. `false` if a frame is missing.
    static func boot(cores n: Int) -> Bool {
        guard n > 0, n <= 504, let table = FrameTable.alloc() else { return false }
        var i = 0
        while i < n {
            guard let rec = FrameTable.alloc() else { return false }
            Crucible.writeWord(rec + wIdle * 8, 1)
            Crucible.writeWord(table + UInt64(i) * 8, rec)
            i += 1
        }
        unsafe cores = table; unsafe count = n; unsafe spread = 0
        Crucible.writeWord(idleCount, UInt64(n))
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

    /// Below `levels` even if a BIND on another core has just taken the thread off the context read here, whose record may be gone (`bind` puts
    /// a queued thread on its new context's level).
    private static func level(_ t: UInt64) -> UInt64 { SchedContext.priority(Thread.sched(t)) & (SchedContext.levels - 1) }

    /// Appends `t` to its level's list (under the core's lock); the level is kept in the thread, so a context reconfigured meanwhile
    /// cannot lose it.
    private static func link(_ r: UInt64, _ t: UInt64) {
        let l = level(t), h = head(r, l)
        Thread.setQueuedLevel(t, l)
        if h == 0 { Thread.setNext(t, t); Thread.setPrev(t, t); setHead(r, l, t); setBit(r, l, true) }
        else {
            let last = Thread.prev(h)
            Thread.setNext(last, t); Thread.setPrev(t, last); Thread.setNext(t, h); Thread.setPrev(h, t)
        }
        Crucible.writeWord(r + wQueued * 8, Crucible.readWord(r + wQueued * 8) + 1)
    }
    private static func unlinkFirst(_ r: UInt64, _ l: UInt64) -> UInt64 {
        let t = head(r, l)
        unlink(r, t)
        return t
    }
    /// Takes `t` off the level it was linked at (under the core's lock; `t` is queued there).
    private static func unlink(_ r: UInt64, _ t: UInt64) {
        let l = Thread.queuedLevel(t)
        if Thread.next(t) == t { setHead(r, l, 0); setBit(r, l, false) }
        else {
            let n = Thread.next(t), p = Thread.prev(t)
            Thread.setNext(p, n); Thread.setPrev(n, p)
            if head(r, l) == t { setHead(r, l, n) }
        }
        Crucible.writeWord(r + wQueued * 8, Crucible.readWord(r + wQueued * 8) - 1)
        if Crucible.readWord(r + wFront * 8) & ~1 == t { Crucible.writeWord(r + wFront * 8, 0) }
        Thread.setNext(t, 0); Thread.setPrev(t, 0)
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

    /// A core says what it is, once, before it runs its first thread.
    static func join(_ core: Int) { Crucible.writeWord(rec(core) + wSlow * 8, Crucible.isSlowCore ? 1 : 0) }
    /// The level `core` runs at, plus one; 0 while it runs nothing. A hint: placement reads it without the core's lock, and never the thread itself,
    /// whose record may be gone.
    private static func runs(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wRuns * 8) }
    static func isSlow(_ core: Int) -> Bool { Crucible.readWord(rec(core) + wSlow * 8) != 0 }
    /// As with `level`, the context may be gone if a BIND has just taken the thread off it: the thread is then placed by one of the two.
    private static func isRealTime(_ t: UInt64) -> Bool { SchedContext.kind(Thread.sched(t)) == SchedKind.fixed.rawValue }
    private static func hasRoom(_ core: Int) -> Bool { isIdle(core) && queued(core) == 0 }

    /// Where a thread should go: its last core while that is idle, else one where it waits behind no equal or better, if there is one; of those, the core
    /// with the fewest queued threads (this core first); of cores with as few, a fast one. A real-time thread goes to a fast core whatever is queued there, if the machine has one.
    static func place(_ t: UInt64) -> Int {
        let last = Thread.lastCore(t)
        let stays = last < coreCount && hasRoom(last)
        if stays, !isSlow(last) { return last }
        let realTime = isRealTime(t)
        let mine = level(t)
        func cost(_ c: Int) -> UInt64 {
            var waits: UInt64 = 0                                                          // 1: it would wait behind its equals or betters there
            if !isIdle(c), runs(c) > mine { waits = 1 }
            if let top = highest(rec(c)), top >= mine { waits = 1 }
            let slow: UInt64 = isSlow(c) ? 1 : 0
            return (queued(c) + (isIdle(c) ? 0 : 1)) * 2 + slow + (realTime ? slow << 32 : 0) + waits << 24
        }
        var best = stays ? last : Crucible.currentCore < coreCount ? Crucible.currentCore : 0
        var least = cost(best), c = 0
        while c < coreCount { let of = cost(c); if of < least { best = c; least = of }; c += 1 }
        return best
    }

    /// Where a thread whose slice has ended on `core` is queued again: there, but one on a slow core moves to a fast one that is idle, and a
    /// real-time one to a fast one in any case.
    private static func again(_ t: UInt64, on core: Int) -> Int {
        guard isSlow(core) else { return core }
        let p = place(t)
        return isSlow(p) || !(isRealTime(t) || hasRoom(p)) ? core : p
    }

    /// Makes `t` runnable on `core` (a new thread, or a woken one). Kicks `core` if it is another one and idle or running less.
    static func enqueue(_ t: UInt64, on core: Int) {
        let r = rec(core)
        lock(r)
        Thread.setLastCore(t, core)                                                       // first: who sees it ready sees where (`settle`)
        Thread.setState(t, .ready)
        link(r, t)
        let cur = Crucible.readWord(r + wCurrent * 8)
        let needsLook = Crucible.readWord(r + wIdle * 8) != 0 || (cur != 0 && level(cur) < level(t))
        let waits = cur != 0 || Crucible.readWord(r + wQueued * 8) > 1                      // alone on a core between two threads: that core picks it next
        unlock(r)
        if needsLook { if core != Crucible.currentCore { Crucible.kick(core) } } else if waits { kickAnIdleCore(but: core, for: t) }
    }

    /// `t` waits behind a running thread: an idle core, if there is one, is kicked to steal it. An idle core arms no timer, so without the
    /// kick it would stay idle while work queues elsewhere (the steal it made on going idle can miss this thread: it marks itself idle
    /// FIRST, then looks, and this side links first, then reads the marks; a full barrier between each side's two steps, so one of the two sees the other).
    /// A fast core first; for a real-time thread no slow one, which would not take it.
    private static func kickAnIdleCore(but busy: Int, for t: UInt64) {
        guard coreCount > 1 else { return }
        atomicMemoryFence(ordering: .sequentiallyConsistent)                              // the thread is linked before this is read
        if idleCores == 0 { return }
        let me = Crucible.currentCore, realTime = isRealTime(t)
        var c = 0, slow = -1
        while c < coreCount {
            if c != busy, c != me, isIdle(c) {
                if !isSlow(c) { Crucible.kick(c); return }
                if slow < 0, !realTime { slow = c }
            }
            c += 1
        }
        if slow >= 0 { Crucible.kick(slow) }
    }

    /// thread_start: places and queues a created thread. A start and a kill of the same created thread (or two starts) on two cores race
    /// for the thread's claim: one acts, the other finds it taken.
    static func start(_ t: UInt64) -> Bool {
        guard Thread.state(t) == .created, Thread.claim(t) else { return false }
        enqueue(t, on: place(t))
        return true
    }

    /// The core picks what to run: the head of its highest non-empty level, with a fresh slice (the context's `beginRun`; a throttled
    /// thread is parked off the queue as blocked until the refill). When its own queue is empty it steals once (`steal`). `nil`: nothing
    /// to run, the core goes idle.
    static func pickNext(_ core: Int) -> UInt64? {
        let r = rec(core)
        var stole = false
        lock(r)
        while true {
            guard let l = highest(r) else {
                if stole || coreCount == 1 { break }
                stole = true
                markIdle(r)    // idle before it looks: a thread queued elsewhere after the look kicks it
                unlock(r)                                                                 // never two cores' locks at once
                let t = steal(into: core)
                lock(r)
                if t != 0 { link(r, t); Thread.setLastCore(t, core) }                     // through the loop like any other: killed, stopped, throttled
                continue
            }
            let front = Crucible.readWord(r + wFront * 8), handed = front != 0 && front & ~1 == head(r, l)
            let t = unlinkFirst(r, l)
            let now = Crucible.nanoseconds()                                              // one reading for the whole pick: each costs a barrier (arm64)
            if handed, now >= Deadlines.sliceEnd(core) { link(r, t); continue }     // the slice it was handed is over: its turn, like any other's (once: it is no longer in front)
            Thread.setState(t, .running)                                                  // stored before the mark is read: a kill after this kicks the core
            if Thread.killed(t) {                                                         // ended by a kill while it waited its turn: never runs
                Thread.setState(t, .exited); unlock(r)
                Threads.ended(t)
                lock(r); continue
            }
            if Thread.stopCount(t) > 0 {                                                  // a debugger holds it: parked until the last resume
                Thread.lockStop(t)                                                        // against a resume ending the last stop now (Debug)
                let held = Thread.stopCount(t) > 0
                if held { Thread.unclaim(t); Thread.setBlockedOn(t, parked); Thread.setState(t, .blocked) }
                let ends = held && Thread.killed(t) && Thread.claim(t)                    // killed since the look above: nobody would wake it
                Thread.unlockStop(t)
                if ends { Thread.setState(t, .exited); unlock(r); Threads.ended(t); lock(r) }
                if held { continue }
            }
            let s = Thread.sched(t)
            guard let slice = SchedContext.beginRun(s, now: now) else {                  // throttled: it waits for the refill on a deadline
                Thread.unclaim(t); Thread.setBlockedOn(t, throttled)
                Deadlines.add(core, t, deadline: SchedContext.refillTime(s), kind: .throttle, index: 0, generation: 0)
                Thread.setState(t, .blocked)
                continue
            }
            Thread.setSlice(t, slice); Thread.setSliceSched(t, s); SchedContext.retain(s)     // given back in `leave`
            Crucible.writeWord(r + wCurrent * 8, t); markBusy(r); Crucible.writeWord(r + wRuns * 8, l + 1)
            Crucible.writeWord(r + wSwitches * 8, Crucible.readWord(r + wSwitches * 8) + 1)
            Crucible.writeWord(r + wCarries * 8, handed ? 1 : 0); Crucible.writeWord(r + wPicked * 8, now)
            CpuTime<TimeWords>.begins(t, at: now)
            unlock(r)
            return t
        }
        Crucible.writeWord(r + wCurrent * 8, 0); markIdle(r); Crucible.writeWord(r + wRuns * 8, 0)
        unlock(r)
        return nil
    }

    /// `lastCore` of a thread between two queues (a steal): `bind` waits for it to land, everything else treats it as no core.
    static let inTransit = 0xffff

    /// Work stealing (06 §4, owner 2026-12-20): `core`'s queue is empty, so it takes the tail of the highest level of the core with the
    /// most queued threads that is running one (the thread that would run there last; an idle core with a queue was kicked and
    /// takes it itself, so stealing from it would only move the work back and forth). The counts are read without locks, as hints; only the victim's lock is
    /// taken, and the caller holds none. A slow core takes no real-time thread: it takes the last of the highest level whose last thread is none,
    /// and looks at the other cores if the first has only such.
    /// 0: nothing to take. The thread comes back ready, linked nowhere, its last core `inTransit`.
    static func steal(into core: Int) -> UInt64 {
        var victim = -1, most: UInt64 = 0, c = 0
        while c < coreCount {
            if c != core, !isIdle(c) { let q = queued(c); if q > most { most = q; victim = c } }      // an idle core was kicked: it runs its own
            c += 1
        }
        guard victim >= 0 else { return 0 }
        let t = take(from: victim, for: core)
        if t != 0 || !isSlow(core) { return t }
        c = 0                                                     // a slow core found only real-time threads there: ordinary ones may wait elsewhere
        while c < coreCount {
            if c != core, c != victim, !isIdle(c), queued(c) > 0 { let t = take(from: c, for: core); if t != 0 { return t } }
            c += 1
        }
        return 0
    }
    private static func take(from victim: Int, for core: Int) -> UInt64 {
        let r = rec(victim)
        lock(r)
        // Its only thread, between two slices or on its way to run, is not one to spare.
        guard Crucible.readWord(r + wCurrent * 8) != 0 || Crucible.readWord(r + wQueued * 8) > 1,
              let t = last(r, realTimeToo: !isSlow(core)) else { unlock(r); return 0 }
        unlink(r, t)
        Thread.setLastCore(t, inTransit)
        Crucible.writeWord(r + wSteals * 8, Crucible.readWord(r + wSteals * 8) + 1)
        unlock(r)
        return t
    }
    /// The last thread of the highest level that has one a core may take (at most one look a level).
    private static func last(_ r: UInt64, realTimeToo: Bool) -> UInt64? {
        guard var l = highest(r) else { return nil }
        while true {
            if bit(r, l) { let t = Thread.prev(head(r, l)); if realTimeToo || !isRealTime(t) { return t } }
            if l == 0 { return nil }
            l -= 1
        }
    }
    /// Threads other cores took from this core's queue.
    static func stolen(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wSteals * 8) }

    /// Whether `core`'s queue holds something more important than what it runs (a kick asks this; the bitmap is read without the lock,
    /// a hint the next pick settles).
    static func outranked(_ core: Int) -> Bool {
        let r = rec(core)
        let cur = Crucible.readWord(r + wCurrent * 8)
        guard cur != 0, let top = highest(r) else { return false }
        return top > level(cur)
    }
    static let throttled: UInt64 = 1 << 63                       // blockedOn: waiting for a budget refill, not on an object
    static let parked: UInt64 = 1 << 62                          // blockedOn: held by a debugger's stop (core/Debug.swift)

    /// The running thread leaves the core: `ticks` of its slice were used. It goes back on the queue (`requeue`), blocks, or exits.
    /// Once its state or the queue shows that, it is anyone's: another core may run it, or kill it, discard it as its domain's last and reap the
    /// domain, before this core takes its next step. So the core is done with everything of the thread's first: its FP registers are saved, what
    /// it did not use of its slice is given back to the context the slice came from (a BIND may have moved the thread), and the core is on the
    /// boot address space, since the reap frees the domain's root and the kernel itself is mapped through the active one.
    static func leave(_ core: Int, requeue: Bool, as end: ThreadState = .blocked, ticks: UInt64) {
        let r = rec(core)
        let t = Crucible.readWord(r + wCurrent * 8)                                       // only this core changes it
        if t != 0 {
            Crucible.activateBoot()
            if end != .exited { Crucible.saveFP(Thread.fpArea(t)) }                       // the registers are still the thread's: the kernel uses none
            let from = Thread.sliceSched(t)
            if from != 0 { SchedContext.endRun(from, slice: Thread.slice(t), used: ticks); Thread.setSliceSched(t, 0); SchedContext.release(from) }
            CpuTime<TimeWords>.stops(t, at: Crucible.nanoseconds())
        }
        lock(r)
        Crucible.writeWord(r + wCurrent * 8, 0)
        Crucible.writeWord(r + wTicks * 8, Crucible.readWord(r + wTicks * 8) + ticks)
        if t != 0, !requeue {                                     // under the lock, so a wake that follows sees it
            if end == .blocked { Thread.nextWait(t); Thread.unclaim(t) }              // the claim is free before the state says blocked: one waker takes it
            Thread.setState(t, end)
        }
        unlock(r)
        if t != 0, requeue { enqueue(t, on: again(t, on: core)) }
    }

    /// Wakes a blocked thread: it queues where `place` says. Anything else is refused (`false`): a wake never makes a thread run twice.
    /// Two cores may wake one thread at once (its waker, and a kill or a resume that cannot know the waker took it out first): the
    /// thread's claim decides, so it is queued once.
    /// `handOver`: `.turn` where the thread this core runs, or ran until this step, called `t` or answers it; `.notice` where it told `t` something and
    /// goes on (`handOver(_:as:)`).
    static func wake(_ t: UInt64, handOver hands: Hands = .no) -> Bool {
        guard Thread.state(t) == .blocked, Thread.claim(t) else { return false }
        Deadlines.remove(t)
        Thread.setBlockedOn(t, 0)
        if hands != .no {                                                                   // no core has room: not one is looked at
            let last = Thread.lastCore(t)                                                   // looked at first: the count is in a line that idle cores write
            if last < coreCount, !isIdle(last), idleCores == 0, handOver(t, as: hands) { return true }
        }
        let to = place(t)
        if hands != .no, !hasRoom(to), handOver(t, as: hands) { return true }               // a core with room: nothing to hand over
        enqueue(t, on: to)
        return true
    }

    /// Queues `t` in front on this core, for what is left of the slice that runs here, where no core has room for it. A caller and its server so take one
    /// slice between them, as the caller alone would, and whoever is queued here waits no longer for it:
    /// the slice's end is not moved, one thread at most is in front, and one that hasn't run by the slice's end goes to the back.
    /// Only between ordinary threads of one level without a budget. A call or an answer takes the place of one a notice put in front, which goes to the
    /// back: who waits for the answer comes before who was told in passing.
    private static func handOver(_ t: UInt64, as hands: Hands) -> Bool {
        let core = Crucible.currentCore
        guard core < coreCount, runs(core) == level(t) + 1, !isRealTime(t), SchedContext.budget(Thread.sched(t)) == 0,
              Crucible.nanoseconds() < Deadlines.sliceEnd(core) else { return false }
        let r = rec(core)
        lock(r)
        let front = Crucible.readWord(r + wFront * 8)
        if front != 0 {
            guard hands == .turn, front & 1 != 0 else { unlock(r); return false }
            unlink(r, front & ~1); link(r, front & ~1)
        }
        Thread.setLastCore(t, core)                                                       // first, as in `enqueue`
        Thread.setState(t, .ready)
        link(r, t)
        setHead(r, Thread.queuedLevel(t), t)                                             // the list is a ring: its last becomes its first
        Crucible.writeWord(r + wFront * 8, hands == .notice ? t | 1 : t)                  // a record is a frame: its low bits are free
        Crucible.writeWord(r + wHandovers * 8, Crucible.readWord(r + wHandovers * 8) + 1)
        unlock(r)
        kickAnIdleCore(but: core, for: t)                                                 // one that has gone idle since `place` looked
        return true
    }
    /// Whether the thread `core` has just picked goes on with the slice of the one before it.
    @inline(__always) static func carries(_ core: Int) -> Bool { Crucible.readWord(rec(core) + wCarries * 8) != 0 }
    /// When `core` picked the thread it runs, in nanoseconds: the clock is read once for all that a switch starts.
    static func pickedAt(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wPicked * 8) }
    static func handovers(_ core: Int) -> UInt64 { Crucible.readWord(rec(core) + wHandovers * 8) }

    /// The refill released a throttled thread: the same as a wake, for threads parked by `pickNext`.
    static func releaseThrottled(_ t: UInt64) -> Bool {
        guard Thread.state(t) == .blocked, Thread.blockedOn(t) == throttled else { return false }
        return wake(t)
    }
}

// MARK: sched(op): a context's new level, a thread's new context, a yield (call 36)
extension Scheduler {
    /// sched CONFIGURE changed `ctx`'s priority from `old`: its queued threads move to the new level. The thread arena is walked with no lock held, and
    /// each of them settled under its core's lock, one at a time, so they come to the new level in the arena's order. A core running a thread of `ctx` is
    /// kicked, so it looks again if something now outranks it. Two reconfigures of one context at once each walk after their own change, and a
    /// thread goes to the level the context has as it is settled, so the last to settle it leaves it at the last one.
    static func relevel(_ ctx: UInt64, from old: UInt64) {
        guard SchedContext.priority(ctx) != old else { return }
        let base = Kernel.arena(.thread)
        var at = Arena.next(base, 0)
        while let i = at {
            if Arena.pinPresent(base, i) {
                let t = Arena.data(base, i)
                if Thread.sched(t) == ctx { _ = settle(t) }
                Arena.unpin(base, i)
            }
            at = Arena.next(base, i + 1)
        }
        var c = 0
        while c < coreCount {
            let r = rec(c)
            lock(r)
            let cur = Crucible.readWord(r + wCurrent * 8), kick = cur != 0 && Thread.sched(cur) == ctx
            unlock(r)
            if kick && c != Crucible.currentCore { Crucible.kick(c) }
            c += 1
        }
    }

    /// Puts `t` at its context's level if it is queued at another: its context, or that one's priority, has just changed. `true`: it is not queued but
    /// throttled, and this took its deadline, so the caller releases it if it likes.
    ///
    /// It ends at the new level, once, whatever else happens to it. Its state, its core and its place in a queue change together under that core's
    /// lock, but for a steal, which leaves it `inTransit` between two of them: so under the lock of the core it says, a ready thread is
    /// in that core's queue. One queued after this looked reads the new level, as `link` reads it after the state was stored, and this reads the
    /// state after the level was (each sequentially consistent: one of the two sees the other). One already running reads it when it is queued again.
    @discardableResult private static func settle(_ t: UInt64, release: Bool = false) -> Bool {
        while true {
            let c = Thread.lastCore(t)
            if c == inTransit { Crucible.relax(); continue }                                     // being stolen: it lands on a queue in a few steps
            guard c < coreCount else { return false }
            let r = rec(c)
            lock(r)
            let s = Thread.state(t)
            if Thread.lastCore(t) != c { unlock(r); continue }                                // queued on another core meanwhile: look there
            if s == .ready, Thread.queuedLevel(t) != level(t) { unlink(r, t); link(r, t) }
            let took = release && s == .blocked && Thread.blockedOn(t) == throttled && Deadlines.take(t)
            unlock(r)
            return took
        }
    }

    /// sched BIND: `t` is scheduled by `ctx` from now on. A queued thread moves to `ctx`'s level under its core's lock; a running one keeps
    /// the slice it has (given back to the context it came from) and takes its next from `ctx`; a thread throttled under its old context is
    /// released, for `ctx`'s budget to decide. The old context's reference goes at the end: a core that was picking `t` as this began may have
    /// read the old one, and it is done with it (or counts its slice) once this has had that core's lock.
    static func bind(_ t: UInt64, to ctx: UInt64) {
        SchedContext.retain(ctx)
        let old = Thread.exchangeSched(t, ctx)
        defer { SchedContext.release(old) }
        if settle(t, release: true) { Thread.setWait(t, kind: .none, index: 0, generation: 0, core: 0); _ = releaseThrottled(t) }
    }

    /// sched YIELD: the running thread on `core` gives up the rest of its slice and goes to the back of its level (what it used is
    /// charged, the rest goes back to its budget). Nothing is timed: no deadline is entered.
    static func yield(_ core: Int, now: UInt64) {
        let t = current(core)
        guard t != 0 else { return }
        let end = Deadlines.sliceEnd(core), slice = Thread.slice(t)
        let left = end > now ? (end - now) / Deadlines.sliceNanoseconds : 0
        leave(core, requeue: true, ticks: left < slice ? slice - left : 0)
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
