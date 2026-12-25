// [BM] A thread (design 01 §2, 06, 10 §6.1): one frame holding its bookkeeping and its saved registers, whose address is the arena
// slot's data word. The registers are the Crucible's (`frameWords` words at `regs`); the core reaches them only through it.
//
// Words: 0 state, 1 domain record, 2 scheduling-context record, 3 next and 4 prev (the run queue's circular links), 5 last core,
// 6 blockedOn (what it waits on: kind | index | generation), 7 waitSerial, 8 saved (10 §6.1: whether the registers are the thread's
// own to read), 9 slice (ticks left of the slice it was given), 10 the core it runs on, 11 exit code, 16.. registers; 141 the time it ran (CpuTime.swift); 144..149 the deadline
// queue's links, the run queue's level and the slice's context (below); 150 the wake claim, 151 the stop count's lock, 152 the call's lock,
// 153 the address it waits on (Wait.swift), 154 and 155 with 12 the list it waits in (ThreadList.swift), 156 the raise that last looked at it (Signal.swift),
// 160 to 164 its place among a core's deadlines and 168 to 172 among an address's waiters (ThreadTree.swift), 173 its turn there (Wait.swift).

enum ThreadState: UInt64 { case created = 0, ready, running, blocked, exited }

enum Thread {
    static let regs: UInt64 = 16
    private static let wState: UInt64 = 0, wDomain: UInt64 = 1, wSched: UInt64 = 2, wNext: UInt64 = 3, wPrev: UInt64 = 4, wLast: UInt64 = 5
    private static let wBlockedOn: UInt64 = 6, wSerial: UInt64 = 7, wSaved: UInt64 = 8, wSlice: UInt64 = 9, wOn: UInt64 = 10, wExit: UInt64 = 11

    static var maxFrameWords: Int { 512 - Int(regs) }

    /// A thread made but not started: `entry`, `sp` and `arg` are its first registers.
    static func create(domain: UInt64, sched: UInt64, entry: UInt64, sp: UInt64, arg: UInt64, core: Int, tls: UInt64 = 0) -> UInt64? {
        guard Crucible.frameWords <= maxFrameWords, let t = FrameTable.alloc() else { return nil }
        Crucible.writeWord(t + wState * 8, ThreadState.created.rawValue)
        Crucible.writeWord(t + wDomain * 8, domain); Crucible.writeWord(t + wSched * 8, sched)
        SchedContext.retain(sched)
        Crucible.writeWord(t + wLast * 8, UInt64(core))
        Crucible.writeWord(t + wTls * 8, tls)
        Crucible.writeWord(t + wClaim * 8, 0); Crucible.writeWord(t + wStopLock * 8, 0); Crucible.writeWord(t + wCallLock * 8, 0)
        Crucible.initFrame(t + regs * 8, entry: entry, sp: sp, arg: arg)
        Crucible.initFP(fpArea(t))
        return t
    }
    /// Part 2 of the arena's destroy (CoreWorld.scrub): the frame goes back. A thread in the arena holds its slot until it has ended
    /// (`setSelf`), so it comes here created or exited; one queued or running (a test's, never registered) is left.
    static func release(_ t: UInt64) {
        let s = state(t)
        guard s == .created || s == .exited || s == .blocked else { return }
        let c = sched(t), from = sliceSched(t)                       // a slice is still out only if the kernel was stopped with the thread running
        FrameTable.free(t); SchedContext.release(c)
        if from != 0 { SchedContext.release(from) }
    }

    /// The state is read and written sequentially consistent: a kill stores its mark and then reads the state, a thread that blocks stores
    /// the state and then reads the mark, so at least one of them sees the other (ThreadKill.swift).
    static func state(_ t: UInt64) -> ThreadState { ThreadState(rawValue: unsafe NativeWorld.load(Crucible.pointer(t + wState * 8), .seqCst)) ?? .exited }
    static func setState(_ t: UInt64, _ s: ThreadState) { unsafe NativeWorld.store(Crucible.pointer(t + wState * 8), s.rawValue, .seqCst) }
    /// The wake claim (word 150): 0 while the thread waits for someone to make it runnable (created, blocked, parked), 1 from the moment one
    /// does. A wake, a start, a kill of a created thread and a parking core that changes its mind each `claim`, and only the one that takes it
    /// from 0 acts, so a thread is never queued twice however many cores try at once. Cleared (`unclaim`) before the state says blocked.
    static func claim(_ t: UInt64) -> Bool { unsafe NativeWorld.exchange(Crucible.pointer(t + wClaim * 8), 1, .seqCst) == 0 }
    static func unclaim(_ t: UInt64) { unsafe NativeWorld.store(Crucible.pointer(t + wClaim * 8), 0, .seqCst) }
    static func claimed(_ t: UInt64) -> Bool { Crucible.readWord(t + wClaim * 8) != 0 }
    private static let wClaim: UInt64 = 150, wStopLock: UInt64 = 151, wCallLock: UInt64 = 152
    static func domain(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wDomain * 8) }
    /// Sequentially consistent, against the state: Scheduler.settle.
    static func sched(_ t: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(t + wSched * 8), .seqCst) }
    /// sched BIND: the thread's context from now on; returns the one before (Scheduler.bind counts both and moves a queued thread).
    static func exchangeSched(_ t: UInt64, _ s: UInt64) -> UInt64 { unsafe NativeWorld.exchange(Crucible.pointer(t + wSched * 8), s, .seqCst) }
    static func next(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wNext * 8) }
    static func setNext(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wNext * 8, v) }
    static func prev(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wPrev * 8) }
    static func setPrev(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wPrev * 8, v) }
    static func lastCore(_ t: UInt64) -> Int { Int(unsafe NativeWorld.load(Crucible.pointer(t + wLast * 8), .acquire)) }
    static func setLastCore(_ t: UInt64, _ c: Int) { unsafe NativeWorld.store(Crucible.pointer(t + wLast * 8), UInt64(c), .release) }
    static func slice(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wSlice * 8) }
    static func setSlice(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wSlice * 8, v) }
    static func blockedOn(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wBlockedOn * 8) }
    static func setBlockedOn(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wBlockedOn * 8, v) }
    /// The address whose tree the thread is in (Wait.swift), 0 for none: written under that tree's lock.
    static func waitAddress(_ t: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(t + 153 * 8), .acquire) }
    static func setWaitAddress(_ t: UInt64, _ v: UInt64) { unsafe NativeWorld.store(Crucible.pointer(t + 153 * 8), v, .release) }
    /// Counts the thread's waits on objects: `Scheduler.leave` adds one as the thread blocks, under the object's lock. A deadline that
    /// comes due reads it with the entry, and the object ends the wait only if it is still that one (`Deadlines.end`): the thread may have
    /// been woken meanwhile and be waiting again, on the same object or another.
    static func waitSerial(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wSerial * 8) }
    static func nextWait(_ t: UInt64) { Crucible.writeWord(t + wSerial * 8, Crucible.readWord(t + wSerial * 8) &+ 1) }
    static func exitCode(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wExit * 8) }
    static func setExit(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wExit * 8, v) }
    static func registers(_ t: UInt64) -> UInt64 { t + regs * 8 }

    // MARK: the call in flight (03 section 1): words 12 to 15 and 50 to 63 are bookkeeping, 64 to 95 the message (a request, then the reply).
    static let message: UInt64 = 64, messageWords: UInt64 = 32
    private static let wCallNext: UInt64 = 12, wSelf: UInt64 = 13, wSelfGen: UInt64 = 14, wCallSerial: UInt64 = 15
    private static let wRecvBuf: UInt64 = 50, wRecvTag: UInt64 = 51, wCallTag: UInt64 = 52, wCallLen: UInt64 = 53, wBadge: UInt64 = 54, wCallState: UInt64 = 55
    private static let wCallEndpoint: UInt64 = 56, wReplyBuf: UInt64 = 57, wReplyCap: UInt64 = 58
    private static let wWaitMask: UInt64 = 60
    private static let wKilled: UInt64 = 120
    private static let wTls: UInt64 = 140
    private static let wStop: UInt64 = 142
    private static let wPendingCall: UInt64 = 143
    // The deadline queue's links (core/Deadlines.swift), under that core's deadline lock: 160 to 164 (ThreadTree.swift), and 147 the core
    // whose queue holds it (+ 1, 0 none). 148 the level the run queue linked it at, 149 the context its current slice came from.
    private static let wDQueue: UInt64 = 147
    private static let wLevel: UInt64 = 148, wSliceSched: UInt64 = 149
    static func deadline(_ t: UInt64) -> UInt64 { ThreadTree.byDeadline.key(t).0 }
    static func deadlineQueue(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wDQueue * 8) }
    static func setDeadlineQueue(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wDQueue * 8, v) }
    static func queuedLevel(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wLevel * 8) }
    static func setQueuedLevel(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wLevel * 8, v) }
    static func sliceSched(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wSliceSched * 8) }
    static func setSliceSched(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wSliceSched * 8, v) }
    /// Words 192 on hold the thread's FP/SIMD state (offset 1536 of the page, so 64-aligned, and 2560 bytes to its end).
    static func fpArea(_ t: UInt64) -> UInt64 { t + 192 * 8 }
    /// The debugger's stops on the thread (10 section 3): while it is above zero the thread is parked instead of run.
    /// Read sequentially consistent: a core that parks the thread stores the state, then reads the count; a resume stores the count, then
    /// reads the state (Scheduler.pickNext, Debug).
    static func stopCount(_ t: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(t + wStop * 8), .seqCst) }
    /// Adds `by` (1 or -1, never below zero); the new count. Two debuggers on two cores: the count's own lock (word 151, a leaf) makes the
    /// read and the write one step.
    static func addStop(_ t: UInt64, _ by: Int) -> UInt64 {
        lockStop(t)
        let v = addStopLocked(t, by)
        unlockStop(t)
        return v
    }
    /// The same, under `lockStop` (a resume decides under it whether the thread it ends the last stop of is parked).
    static func addStopLocked(_ t: UInt64, _ by: Int) -> UInt64 {
        let n = Crucible.readWord(t + wStop * 8)
        let v = by < 0 ? (n > 0 ? n - 1 : 0) : n + 1
        unsafe NativeWorld.store(Crucible.pointer(t + wStop * 8), v, .seqCst)
        return v
    }
    /// The stop count's lock: a core parks a stopped thread under it, and a resume reads the parking under it, so the last resume and
    /// the parking cannot pass each other (a leaf: after a core's lock, never before one).
    static func lockStop(_ t: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(t + wStopLock * 8)) }
    static func unlockStop(_ t: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(t + wStopLock * 8)) }
    /// The call (number + 1) the thread is blocked in, for CallStatuses: its status is noted as the thread runs again. 0: none.
    static func pendingCall(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wPendingCall * 8) }
    static func setPendingCall(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wPendingCall * 8, v) }
    /// The thread pointer the kernel loads whenever the thread is switched in (thread_create's last argument).
    static func tls(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wTls * 8) }
    /// Set by a kill: the thread ends at its next entry to the kernel, or is discarded when a core picks it (it never runs again).
    /// Sequentially consistent, against the state (see `state`).
    static func killed(_ t: UInt64) -> Bool { unsafe NativeWorld.load(Crucible.pointer(t + wKilled * 8), .seqCst) != 0 }
    static func setKilled(_ t: UInt64) { unsafe NativeWorld.store(Crucible.pointer(t + wKilled * 8), 1, .seqCst) }
    /// Set while the thread's call is a fault the kernel made for it (slice 8c): a failed call ends its domain instead of giving it a status.
    static func faultCall(_ t: UInt64) -> Bool { Crucible.readWord(t + 62 * 8) != 0 }
    static func setFaultCall(_ t: UInt64, _ v: Bool) { Crucible.writeWord(t + 62 * 8, v ? 1 : 0) }
    /// What the thread waits on, for a kill to take it out (the deadline queue sets the core too).
    static func setWaitObject(_ t: UInt64, kind: WaitKind, index: UInt64, generation: UInt64) {
        Crucible.writeWord(t + wWaitKind * 8, kind.rawValue); Crucible.writeWord(t + wWaitIndex * 8, index); Crucible.writeWord(t + wWaitGen * 8, generation)
    }
    /// The registration slots of the events a Wait_Set drain has staged (8 words from 121).
    static func slotWord(_ t: UInt64, _ k: UInt64) -> UInt64 { t + (121 + k) * 8 }
    private static let wWaitCore: UInt64 = 116, wWaitKind: UInt64 = 117, wWaitIndex: UInt64 = 118, wWaitGen: UInt64 = 119
    static func waitCore(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wWaitCore * 8) }
    static func clearWaitCore(_ t: UInt64) { Crucible.writeWord(t + wWaitCore * 8, 0) }
    static func waitKind(_ t: UInt64) -> WaitKind { WaitKind(rawValue: Crucible.readWord(t + wWaitKind * 8)) ?? .none }
    static func waitIndex(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wWaitIndex * 8) }
    static func waitGeneration(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wWaitGen * 8) }
    static func setWait(_ t: UInt64, kind: WaitKind, index: UInt64, generation: UInt64, core: Int) {
        Crucible.writeWord(t + wWaitCore * 8, UInt64(core)); Crucible.writeWord(t + wWaitKind * 8, kind.rawValue)
        Crucible.writeWord(t + wWaitIndex * 8, index); Crucible.writeWord(t + wWaitGen * 8, generation)
    }
    static func waitMask(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wWaitMask * 8) }
    static func setWaitMask(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wWaitMask * 8, v) }
    static func messageAddress(_ t: UInt64) -> UInt64 { t + message * 8 }
    /// Capabilities staged for a message (up to 3, 5 words each from word 100): kind, object index, object generation, rights, extra.
    static let maxCaps: UInt64 = 3
    private static let wCaps: UInt64 = 59, wStaged: UInt64 = 100
    static func stagedCount(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCaps * 8) }
    static func setStagedCount(_ t: UInt64, _ n: UInt64) { Crucible.writeWord(t + wCaps * 8, n) }
    static func staged(_ t: UInt64, _ i: UInt64) -> CapTable.Entry? {
        let b = t + (wStaged + i * 5) * 8
        guard let k = Kind(rawValue: UInt32(truncatingIfNeeded: Crucible.readWord(b))) else { return nil }
        return CapTable.Entry(kind: k, index: Crucible.readWord(b + 8), objectGeneration: Crucible.readWord(b + 16),
                              rights: Rights(bits: UInt32(truncatingIfNeeded: Crucible.readWord(b + 24))), extra: Crucible.readWord(b + 32))
    }
    static func stage(_ t: UInt64, _ i: UInt64, _ e: CapTable.Entry) {
        let b = t + (wStaged + i * 5) * 8
        Crucible.writeWord(b, UInt64(e.kind.rawValue)); Crucible.writeWord(b + 8, e.index); Crucible.writeWord(b + 16, e.objectGeneration)
        Crucible.writeWord(b + 24, UInt64(e.rights.bits)); Crucible.writeWord(b + 32, e.extra)
    }
    /// The raise of the signal it waits on that last looked at it, or was the last as it came (Signal.swift).
    static func seenRaise(_ t: UInt64) -> UInt64 { Crucible.readWord(t + 156 * 8) }
    static func setSeenRaise(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + 156 * 8, v) }
    /// Its turn among the waiters of its address's tree (Wait.swift).
    static func waitTurn(_ t: UInt64) -> UInt64 { Crucible.readWord(t + 173 * 8) }
    static func setWaitTurn(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + 173 * 8, v) }
    static func callNext(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCallNext * 8) }
    static func setCallNext(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wCallNext * 8, v) }
    /// The thread's own arena slot (set when it is registered), which a reply token names.
    static func selfIndex(_ t: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(t + wSelf * 8), .seqCst) }
    static func selfGeneration(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wSelfGen * 8) }
    /// Says which slot holds the record. From here the thread's life holds that slot, until `Threads.ended`: the domain that made the thread
    /// can end first, and its sweep destroys the slot of a thread that still runs, waits in an object's queue or has not been discarded yet. A
    /// kill on another core may have found the thread in the arena and ended it before the hold was there: then it is given up here (one of
    /// the two sees the other, both sequentially consistent).
    static func setSelf(_ t: UInt64, index: UInt64, generation: UInt64) {
        Crucible.writeWord(t + wSelfGen * 8, generation)
        unsafe NativeWorld.store(Crucible.pointer(t + wSelf * 8), index, .seqCst)
        let base = Kernel.arena(.thread)
        if Arena.hold(base, index, generation: generation), state(t) == .exited { Arena.endHold(base, index, data: t) }
    }
    static func callSerial(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCallSerial * 8) }
    static func nextCallSerial(_ t: UInt64) -> UInt64 { let s = callSerial(t) + 1; Crucible.writeWord(t + wCallSerial * 8, s); return s }
    static func callTag(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCallTag * 8) }
    static func callLen(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCallLen * 8) }
    static func setCall(_ t: UInt64, tag: UInt64, words: UInt64) { Crucible.writeWord(t + wCallTag * 8, tag); Crucible.writeWord(t + wCallLen * 8, words) }
    static func badge(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wBadge * 8) }
    static func setBadge(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wBadge * 8, v) }
    /// Where the thread's call is: queued on an endpoint, taken (a server holds its token: a reply is owed), in the hands of the step that
    /// delivers it (`callDropped`: its token was closed meanwhile), or of the step that answers it. In the last three the thread is that step's,
    /// which owes it the wake (ThreadKill.swift).
    static let callNone: UInt64 = 0, callQueued: UInt64 = 1, callTaken: UInt64 = 2, callDelivering: UInt64 = 3, callAnswering: UInt64 = 4, callDropped: UInt64 = 5
    /// The lock of the state's changes out of `callTaken` and the delivery (a leaf, the thread's own).
    static func lockCall(_ t: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(t + wCallLock * 8)) }
    static func unlockCall(_ t: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(t + wCallLock * 8)) }
    static func callState(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCallState * 8) }
    static func setCallState(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wCallState * 8, v) }
    static func callEndpoint(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wCallEndpoint * 8) }
    static func setCallEndpoint(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wCallEndpoint * 8, v) }
    /// Where the thread wants the reply (a caller) or the next request (a receiver): a user buffer and its size in words.
    static func replyBuffer(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wReplyBuf * 8) }
    static func replyCapacity(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wReplyCap * 8) }
    static func setReplyBuffer(_ t: UInt64, _ va: UInt64, words: UInt64) { Crucible.writeWord(t + wReplyBuf * 8, va); Crucible.writeWord(t + wReplyCap * 8, words) }
}
