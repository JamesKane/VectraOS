// [BM] Wait_Set (design 03 §5): one thread blocks for the next events of many sources. A set holds up to 63 registrations (one frame of
// 64-byte records); a registration names one source (a Signal or an Endpoint so far), the bits it watches, a cookie, and the bits raised
// since the last drain. Events COALESCE: a raise ORs into the registration, which is queued once; a drain takes the bits and clears
// them, so a raise after a drain queues it again. A watch copies what is already set (no lost wakeup). A destroyed source posts one
// DEAD event for each registration, and delivery frees the registration, so there is always room. One waiter a set (a second is Busy).
//
// Locks: the source's, then the set's (a source posts under its own lock). A set that ends walks its registrations and takes each
// source's lock alone, so it never holds the set's while it waits for a source's: nothing posts to a set once its last pin is gone.
// A post pins the set, and its pin may be the last one, taken or refused, so the poster gives it back (`told`) only after it has dropped
// its own lock.
// A poster wakes the waiter by RESTARTING its call (the saved pc moves back over the `svc`): the waiter drains for itself, in its own
// context, where its buffer can be written; the poster never touches a user page under the locks.
//
// Set record (one frame): word 0 lock, 1 first ready registration (slot + 1), 2 last, 3 the waiter, 4 registrations in use, 5 the free
// list (slot + 1), 6 and 7 the set's own arena index and generation. Registration slot i is the 8 words from word 8 * (i + 1):
// 0 flags (1 active, 2 queued, 4 DEAD), 1 source kind, 2 source index, 3 source generation, 4 mask, 5 pending bits, 6 cookie, 7 next ready.
// A source keeps up to 8 watcher entries from its word 16: two words each, (set index << 8 | slot) + 1 and the set's generation.

enum WaitSets {
    static let slots: UInt64 = 63, maxEvents: UInt64 = 8, maxWatchers: UInt64 = 8
    static let watchersFrom: UInt64 = 16
    /// Where a source's watcher entries start: a Domain's record keeps its mappings low, so its entries sit at the end (words 496 to 511).
    static func entriesFrom(_ kind: Kind) -> UInt64 { kind == .domain ? 496 : watchersFrom }
    private static let wLock: UInt64 = 0, wFirst: UInt64 = 1, wLast: UInt64 = 2, wWaiter: UInt64 = 3, wUsed: UInt64 = 4, wFree: UInt64 = 5, wIndex: UInt64 = 6, wGen: UInt64 = 7
    private static let fActive: UInt64 = 1, fQueued: UInt64 = 2, fDead: UInt64 = 4

    private static func reg(_ s: UInt64, _ i: UInt64) -> UInt64 { s + 8 * (i + 1) * 8 }
    private static func get(_ s: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(s + w * 8) }
    private static func put(_ s: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(s + w * 8, v) }
    private static func lock(_ s: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(s + wLock * 8)) }
    private static func unlock(_ s: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(s + wLock * 8)) }
    static func registrations(_ s: UInt64) -> UInt64 { get(s, wUsed) }

    /// A new set's record; `index` and `generation` are its arena slot's (the sources name it by them).
    static func create() -> UInt64? {
        guard let s = FrameTable.alloc() else { return nil }
        var i: UInt64 = 0
        while i < slots { Crucible.writeWord(reg(s, i) + 7 * 8, i + 1 < slots ? i + 2 : 0); i += 1 }      // the free list through every record
        put(s, wFree, 1)
        return s
    }
    static func setIdentity(_ s: UInt64, index: UInt64, generation: UInt64) { put(s, wIndex, index); put(s, wGen, generation) }

    // MARK: the ready list and posting (under the set's lock)

    private static func link(_ s: UInt64, _ i: UInt64) {
        let r = reg(s, i)
        Crucible.writeWord(r, Crucible.readWord(r) | fQueued); Crucible.writeWord(r + 7 * 8, 0)
        if get(s, wLast) == 0 { put(s, wFirst, i + 1) } else { Crucible.writeWord(reg(s, get(s, wLast) - 1) + 7 * 8, i + 1) }
        put(s, wLast, i + 1)
    }
    private static func linkFirst(_ s: UInt64, _ i: UInt64) {
        let r = reg(s, i)
        Crucible.writeWord(r, Crucible.readWord(r) | fQueued); Crucible.writeWord(r + 7 * 8, get(s, wFirst))
        put(s, wFirst, i + 1)
        if get(s, wLast) == 0 { put(s, wLast, i + 1) }
    }
    private static func unlinkAt(_ s: UInt64, _ i: UInt64) {                                   // takes a queued registration out of the list
        var prev: UInt64 = 0, n = get(s, wFirst)
        while n != 0 {
            let next = Crucible.readWord(reg(s, n - 1) + 7 * 8)
            if n == i + 1 {
                if prev == 0 { put(s, wFirst, next) } else { Crucible.writeWord(reg(s, prev - 1) + 7 * 8, next) }
                if next == 0 { put(s, wLast, prev) }
                break
            }
            prev = n; n = next
        }
        Crucible.writeWord(reg(s, i), Crucible.readWord(reg(s, i)) & ~fQueued)
    }
    private static func freeReg(_ s: UInt64, _ i: UInt64) {
        let r = reg(s, i)
        var k: UInt64 = 0
        while k < 7 { Crucible.writeWord(r + k * 8, 0); k += 1 }
        Crucible.writeWord(r + 7 * 8, get(s, wFree)); put(s, wFree, i + 1); put(s, wUsed, get(s, wUsed) - 1)
    }
    /// Wakes the waiter (if any) to drain: its call is issued again. Under the set's lock; the wake itself waits until it drops.
    private static func takeWaiter(_ s: UInt64) -> UInt64 {
        let w = get(s, wWaiter)
        if w != 0 { put(s, wWaiter, 0); Crucible.restartCall(Thread.registers(w)); Thread.setPendingCall(w, 0) }     // issued again: no status yet
        return w
    }

    /// The sets a source has posted to, or tried to, each with a pin still counted (its index + 1; 0 none). The source gives this to `told` once its lock is dropped.
    struct Told { fileprivate var sets = InlineArray<8, UInt64>(repeating: 0) }

    /// Gives back the pins of a post. The caller holds no source's lock: a set that ended meanwhile ends here (`close`), and that takes the
    /// lock of every source it watches, the poster's too.
    static func told(_ t: Told) {
        var i = 0
        while i < Int(maxWatchers) { if t.sets[i] != 0 { Arena.unpin(Kernel.arena(.waitSet), t.sets[i] - 1) }; i += 1 }
    }

    /// A source posts `bits` to each of its watchers (its own lock held).
    static func post(_ src: UInt64, from: UInt64 = watchersFrom, bits: UInt64, handOver: Bool = false) -> Told {
        var t = Told(), i: UInt64 = 0
        while i < maxWatchers {
            t.sets[Int(i)] = deliver(Crucible.readWord(src + (from + i * 2) * 8), Crucible.readWord(src + (from + i * 2 + 1) * 8), bits: bits, dead: false, handOver: handOver)
            i += 1
        }
        return t
    }

    /// Posts to the registration the watcher entry `(e0, e1)` names, if its set is alive. The pin stays counted either way: the set's index + 1,
    /// or 0 for no entry.
    private static func deliver(_ e0: UInt64, _ e1: UInt64, bits: UInt64, dead: Bool, handOver: Bool = false) -> UInt64 {
        guard e0 != 0 else { return 0 }
        let slot = (e0 - 1) & 0xff, setIndex = (e0 - 1) >> 8
        let base = Kernel.arena(.waitSet)
        guard case .pinned = Arena.countPin(base, setIndex, generation: e1) else { return setIndex + 1 }
        let s = Arena.data(base, setIndex)
        lock(s)
        let r = reg(s, slot)
        let f = Crucible.readWord(r)
        var waiter: UInt64 = 0
        if f & fActive != 0 {
            if dead { Crucible.writeWord(r, f | fDead) } else { Crucible.writeWord(r + 5 * 8, Crucible.readWord(r + 5 * 8) | (bits & Crucible.readWord(r + 4 * 8))) }
            if dead || Crucible.readWord(r + 5 * 8) != 0, Crucible.readWord(r) & fQueued == 0 { link(s, slot) }
            if dead || Crucible.readWord(r + 5 * 8) != 0 { waiter = takeWaiter(s) }
        }
        unlock(s)
        if waiter != 0 { _ = Scheduler.wake(waiter, handOver: handOver) }
        return setIndex + 1
    }

    // MARK: a source's watcher entries (the caller holds the source's lock)

    static func entryFree(_ src: UInt64, from: UInt64 = watchersFrom) -> UInt64? {
        var i: UInt64 = 0
        while i < maxWatchers { if Crucible.readWord(src + (from + i * 2) * 8) == 0 { return i }; i += 1 }
        return nil
    }
    static func entryFind(_ src: UInt64, setIndex: UInt64, slot: UInt64, from: UInt64 = watchersFrom) -> UInt64? {
        var i: UInt64 = 0
        while i < maxWatchers { if Crucible.readWord(src + (from + i * 2) * 8) == (setIndex << 8 | slot) + 1 { return i }; i += 1 }
        return nil
    }
    /// Each watcher of `src` is told it is gone (the source's part 2, its lock held; `told` after it).
    static func sourceEnds(_ src: UInt64, from: UInt64 = watchersFrom) -> Told {
        var t = Told(), i: UInt64 = 0
        while i < maxWatchers {
            let e0 = Crucible.readWord(src + (from + i * 2) * 8), e1 = Crucible.readWord(src + (from + i * 2 + 1) * 8)
            Crucible.writeWord(src + (from + i * 2) * 8, 0)
            t.sets[Int(i)] = deliver(e0, e1, bits: 0, dead: true)
            i += 1
        }
        return t
    }
    /// The bits a source has set that `mask` asks for (its lock held): what a new watch is shown.
    private static func current(_ kind: Kind, _ rec: UInt64, _ mask: UInt64) -> UInt64 {
        kind == .signal || kind == .line ? Signals.bits(rec) & mask : kind == .domain ? (Domain.state(rec) == 3 ? 1 & mask : 0) : (Ipc.queued(rec) != 0 ? 1 & mask : 0)
    }
    private static func lockSource(_ kind: Kind, _ rec: UInt64) { if kind == .signal || kind == .line { Signals.lockRecord(rec) } else if kind == .domain { Domain.lockWatchers(rec) } else { Ipc.lockRecord(rec) } }
    private static func unlockSource(_ kind: Kind, _ rec: UInt64) { if kind == .signal || kind == .line { Signals.unlockRecord(rec) } else if kind == .domain { Domain.unlockWatchers(rec) } else { Ipc.unlockRecord(rec) } }
    /// The ends of a set's registration in its source (the source's lock held).
    private static func dropEntry(_ src: UInt64, setIndex: UInt64, slot: UInt64, from: UInt64) {
        if let i = entryFind(src, setIndex: setIndex, slot: slot, from: from) { Crucible.writeWord(src + (from + i * 2) * 8, 0); Crucible.writeWord(src + (from + i * 2 + 1) * 8, 0) }
    }

    // MARK: watch

    /// waitset_watch: `mask` 0 takes the registration off; a source watched already has its mask and cookie replaced (pending bits kept).
    static func watch(set s: UInt64, source kind: Kind, sourceIndex: UInt64, sourceGeneration: UInt64, source rec: UInt64, mask: UInt64, cookie: UInt64) -> Status {
        let setIndex = get(s, wIndex), setGen = get(s, wGen)
        lockSource(kind, rec)
        lock(s)
        var found: UInt64? = nil, i: UInt64 = 0
        while i < slots {                                                                       // a registration for this source already?
            let r = reg(s, i)
            if Crucible.readWord(r) & fActive != 0, Crucible.readWord(r + 8) == UInt64(kind.rawValue), Crucible.readWord(r + 16) == sourceIndex, Crucible.readWord(r + 24) == sourceGeneration { found = i; break }
            i += 1
        }
        var status = Status.ok
        if let slot = found {
            let r = reg(s, slot)
            if mask == 0 {
                if Crucible.readWord(r) & fQueued != 0 { unlinkAt(s, slot) }
                dropEntry(rec, setIndex: setIndex, slot: slot, from: entriesFrom(kind))
                freeReg(s, slot)
            } else {
                Crucible.writeWord(r + 4 * 8, mask); Crucible.writeWord(r + 6 * 8, cookie)
                Crucible.writeWord(r + 5 * 8, Crucible.readWord(r + 5 * 8) & mask)
            }
        } else if mask != 0 {
            let n = get(s, wFree)
            if n == 0 { status = .limit }
            else if let e = entryFree(rec, from: entriesFrom(kind)) {
                let slot = n - 1, r = reg(s, slot)
                put(s, wFree, Crucible.readWord(r + 7 * 8)); put(s, wUsed, get(s, wUsed) + 1)
                Crucible.writeWord(r, fActive); Crucible.writeWord(r + 8, UInt64(kind.rawValue)); Crucible.writeWord(r + 16, sourceIndex)
                Crucible.writeWord(r + 24, sourceGeneration); Crucible.writeWord(r + 32, mask); Crucible.writeWord(r + 48, cookie)
                Crucible.writeWord(r + 40, current(kind, rec, mask))                          // what is already set is shown
                Crucible.writeWord(rec + (entriesFrom(kind) + e * 2) * 8, (setIndex << 8 | slot) + 1); Crucible.writeWord(rec + (entriesFrom(kind) + e * 2 + 1) * 8, setGen)
                if Crucible.readWord(r + 40) != 0 { link(s, slot) }
            } else { status = .limit }
        }
        let waiter = status == .ok && get(s, wFirst) != 0 ? takeWaiter(s) : 0
        unlock(s)
        unlockSource(kind, rec)
        if waiter != 0 { _ = Scheduler.wake(waiter) }
        return status
    }

    // MARK: wait

    /// waitset_wait: up to `capacity` (at most 8) events into the user buffer, or sleep until there is one.
    static func wait(set s: UInt64, buffer: UInt64, capacity: UInt64, deadline: UInt64, me: UInt64, core: Int) -> IpcOutcome {
        guard capacity >= 1 else { return .result(status: .invalid, r1: 0, r2: 0, r3: 0, r4: 0) }
        let want = min(capacity, maxEvents)
        lock(s)
        if get(s, wWaiter) != 0 && get(s, wWaiter) != me { unlock(s); return .result(status: .busy, r1: 0, r2: 0, r3: 0, r4: 0) }
        var n: UInt64 = 0
        let out = Thread.messageAddress(me)
        while n < want, get(s, wFirst) != 0 {
            let i = get(s, wFirst) - 1, r = reg(s, i)
            put(s, wFirst, Crucible.readWord(r + 7 * 8)); if get(s, wFirst) == 0 { put(s, wLast, 0) }
            let f = Crucible.readWord(r)
            Crucible.writeWord(r, f & ~fQueued)
            Crucible.writeWord(out + n * 32, Crucible.readWord(r + 48)); Crucible.writeWord(out + n * 32 + 8, Crucible.readWord(r + 40))
            Crucible.writeWord(out + n * 32 + 16, Crucible.readWord(r + 8) | (f & fDead != 0 ? 1 << 32 : 0)); Crucible.writeWord(out + n * 32 + 24, 0); Crucible.writeWord(Thread.slotWord(me, n), i)
            Crucible.writeWord(r + 40, 0)                                                    // taken: a raise after this queues it again
            n += 1
        }
        if n > 0 { unlock(s); return deliver(set: s, events: n, buffer: buffer, me: me) }
        guard deadline != 1 else { unlock(s); return .result(status: .wouldBlock, r1: 0, r2: 0, r3: 0, r4: 0) }
        if deadline != 0 {
            guard deadline > Crucible.nanoseconds() else { unlock(s); return .result(status: .timedOut, r1: 0, r2: 0, r3: 0, r4: 0) }
            Deadlines.add(core, me, deadline: deadline, kind: .waitSet, index: get(s, wIndex), generation: get(s, wGen))
        }
        put(s, wWaiter, me)
        Thread.setWaitObject(me, kind: .waitSet, index: get(s, wIndex), generation: get(s, wGen))
        Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)
        let ends = Thread.killed(me)                                                         // killed as it went to sleep: out again (ThreadKill.swift)
        if ends { put(s, wWaiter, 0) }
        unlock(s)
        if ends { _ = Scheduler.wake(me) }
        return .blocked
    }

    /// Copies the staged events out. A fault puts every bit back, so nothing is lost; a registration whose DEAD was delivered is freed.
    private static func deliver(set s: UInt64, events n: UInt64, buffer: UInt64, me: UInt64) -> IpcOutcome {
        let staged = Thread.messageAddress(me)
        let ok = UserMemory.write(Thread.domain(me), buffer, words: n * 4, from: staged)
        lock(s)
        var k: UInt64 = 0
        while k < n {
            let i = Crucible.readWord(Thread.slotWord(me, k)), r = reg(s, i)
            let dead = Crucible.readWord(staged + k * 32 + 16) >> 32 != 0                 // what this event told: a source that has ended since is queued to be told of
            if !ok {
                Crucible.writeWord(r + 40, Crucible.readWord(r + 40) | Crucible.readWord(staged + k * 32 + 8))
                if Crucible.readWord(r) & fQueued == 0 { linkFirst(s, i) }
            } else if dead { freeReg(s, i) }
            k += 1
        }
        unlock(s)
        return ok ? .result(status: .ok, r1: n, r2: 0, r3: 0, r4: 0) : .result(status: .invalid, r1: 0, r2: 0, r3: 0, r4: 0)
    }

    /// The waiter's deadline: it is taken off (`true`) unless an event woke it first (given `serial`, or it waits again: Thread.waitSerial).
    static func cancel(_ s: UInt64, _ t: UInt64, serial: UInt64? = nil) -> Bool {
        lock(s)
        let was = get(s, wWaiter) == t && (serial == nil || Thread.waitSerial(t) == serial)
        if was { put(s, wWaiter, 0) }
        unlock(s)
        return was
    }

    // MARK: the set ends (part 2)

    static func close(_ s: UInt64) {
        let setIndex = get(s, wIndex)
        var i: UInt64 = 0
        while i < slots {
            let r = reg(s, i)
            if Crucible.readWord(r) & fActive != 0, Crucible.readWord(r) & fDead == 0, let kind = Kind(rawValue: UInt32(truncatingIfNeeded: Crucible.readWord(r + 8))) {
                let base = Kernel.arena(kind)
                if case .pinned = Arena.pin(base, Crucible.readWord(r + 16), generation: Crucible.readWord(r + 24)) {
                    let rec = Arena.data(base, Crucible.readWord(r + 16))
                    lockSource(kind, rec); dropEntry(rec, setIndex: setIndex, slot: i, from: entriesFrom(kind)); unlockSource(kind, rec)
                    Arena.unpin(base, Crucible.readWord(r + 16))
                }
            }
            i += 1
        }
        let w = get(s, wWaiter)
        if w != 0 { Crucible.setResult(Thread.registers(w), 0, UInt64(Status.revoked.rawValue)); _ = Scheduler.wake(w) }
        FrameTable.free(s)
    }
}
