// [BM] The scheduling context (design 06 §2, §3): a priority, a quantum, and a budget taken in slices. This slice has the Fixed
// and Timeshare kinds; Deadline, class and ISA filtering, `reserve`, feedback and parent charging are stored as zero and refused
// `Unsupported` when asked for, so nothing silently ignores them. The record is one frame, whose address is the arena slot's data
// word (a smaller record in a shared table is a later packing).
//
// Words: 0 kind, 1 priority, 2 quantum (ticks), 3 budget per period (0 = unlimited), 4 period, 5 remaining (a signed count the
// cores take slices from), 6 refill time (nanoseconds; 0 until the first run starts the first period), 7 throttles, 8 the lock of
// `configure` (alone: it serializes reconfigurations of one context, and is taken before a core's lock, never under one), 9 the references:
// one of its arena slot's (or of the kernel that made it), one of each thread bound to it, one of each slice taken from it. The frame goes at
// the last: the domain that made a context can end while a thread of another still runs on it, or a killed one has its slice to give back.
// The refill is lazy: the first core to begin a run at or after the refill time makes the budget whole and starts the next period.
// A thread throttled meanwhile waits on a deadline at the refill time, which releases it (core/Deadlines.swift). The deadline queue
// has no capacity, so a throttled thread always waits for its refill and a context never overruns its budget by more than a slice.
// Quantum, budget and period are below 2^32 ticks.

/// Fixed is real-time: its threads run on fast cores alone, where the machine has slow ones too (core/Scheduler.swift).
enum SchedKind: UInt64 { case fixed = 0, timeshare = 1 }

enum SchedContext {
    static let levels: UInt64 = 256
    private static let wKind: UInt64 = 0, wPriority: UInt64 = 1, wQuantum: UInt64 = 2, wBudget: UInt64 = 3, wPeriod: UInt64 = 4
    private static let wRemaining: UInt64 = 5, wRefill: UInt64 = 6, wThrottles: UInt64 = 7, wLock: UInt64 = 8, wReferences: UInt64 = 9
    static let maxTicks: UInt64 = 1 << 32

    static func valid(priority: UInt64, quantum: UInt64, budget: UInt64, period: UInt64) -> Bool {
        priority < levels && quantum > 0 && quantum < maxTicks && budget < maxTicks && period < maxTicks && (budget == 0) == (period == 0)
    }

    static func create(kind: SchedKind, priority: UInt64, quantum: UInt64, budget: UInt64, period: UInt64) -> UInt64? {
        guard valid(priority: priority, quantum: quantum, budget: budget, period: period) else { return nil }
        guard let rec = FrameTable.alloc() else { return nil }
        Crucible.writeWord(rec + wKind * 8, kind.rawValue); Crucible.writeWord(rec + wPriority * 8, priority)
        Crucible.writeWord(rec + wQuantum * 8, quantum); Crucible.writeWord(rec + wBudget * 8, budget)
        Crucible.writeWord(rec + wPeriod * 8, period); Crucible.writeWord(rec + wRemaining * 8, budget)
        Crucible.writeWord(rec + wReferences * 8, 1)
        return rec
    }
    static func retain(_ rec: UInt64) { _ = unsafe CoreWorld.fetchAdd(word(rec, wReferences), 1, .relaxed) }
    static func release(_ rec: UInt64) { if unsafe CoreWorld.fetchAdd(word(rec, wReferences), UInt64.max, .acqRel) == 1 { FrameTable.free(rec) } }

    /// Sequentially consistent, against a thread's state: Scheduler.settle.
    static func priority(_ rec: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(rec + wPriority * 8), .seqCst) }
    static func quantum(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wQuantum * 8) }
    static func budget(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wBudget * 8) }
    static func remaining(_ rec: UInt64) -> Int64 { Int64(bitPattern: Crucible.readWord(rec + wRemaining * 8)) }
    static func throttles(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wThrottles * 8) }
    static func kind(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wKind * 8) }
    static func period(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wPeriod * 8) }

    private static func word(_ rec: UInt64, _ w: UInt64) -> UnsafeMutableRawPointer { unsafe Crucible.pointer(rec + w * 8) }

    /// 06 §3 `begin_run`: the slice (in ticks) a core may run a thread of this context, or `nil` to throttle it until the refill. One
    /// atomic add takes the quantum; a short or empty budget gives back what it could not use. An unlimited context takes none.
    static func beginRun(_ rec: UInt64, now: UInt64) -> UInt64? {
        let q = quantum(rec)
        guard budget(rec) != 0 else { return q }
        refillIfDue(rec, now: now)
        let old = Int64(bitPattern: unsafe CoreWorld.fetchAdd(word(rec, wRemaining), 0 &- q, .acqRel))
        if old >= Int64(q) { return q }
        if old > 0 { _ = unsafe CoreWorld.fetchAdd(word(rec, wRemaining), UInt64(Int64(q) - old), .acqRel); return UInt64(old) }
        _ = unsafe CoreWorld.fetchAdd(word(rec, wRemaining), q, .acqRel)
        _ = unsafe CoreWorld.fetchAdd(word(rec, wThrottles), 1, .relaxed)
        return nil
    }

    /// What the core did not use of its slice goes back.
    static func endRun(_ rec: UInt64, slice: UInt64, used: UInt64) {
        guard budget(rec) != 0, used < slice else { return }
        _ = unsafe CoreWorld.fetchAdd(word(rec, wRemaining), slice - used, .acqRel)
    }

    /// The period's refill: the budget is whole again; a throttled thread is released by the caller (06 §2: reconfiguring never refills).
    static func refill(_ rec: UInt64, now: UInt64) {
        Crucible.writeWord(rec + wRemaining * 8, budget(rec))
        unsafe CoreWorld.store(word(rec, wRefill), now &+ periodNanoseconds(rec), .release)
    }
    /// When the budget is next made whole (nanoseconds).
    static func refillTime(_ rec: UInt64) -> UInt64 { unsafe CoreWorld.load(word(rec, wRefill), .acquire) }
    private static func periodNanoseconds(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wPeriod * 8) &* Deadlines.sliceNanoseconds }

    /// Makes the budget whole if its period has ended: one core wins the exchange of the refill time and stores the budget.
    private static func refillIfDue(_ rec: UInt64, now: UInt64) {
        let at = refillTime(rec)
        if at == 0 {                                                                                // the first run starts the first period
            _ = unsafe CoreWorld.exchange(word(rec, wRefill), now &+ periodNanoseconds(rec), .acqRel)
            return
        }
        guard at <= now, unsafe CoreWorld.exchange(word(rec, wRefill), now &+ periodNanoseconds(rec), .acqRel) == at else { return }
        unsafe CoreWorld.store(word(rec, wRemaining), budget(rec), .release)
    }

    /// sched CONFIGURE (06 §2): new values for every field; `false` if they are not valid. The budget is never refilled by it: the
    /// remaining budget is cut to the new budget if that is smaller, and kept otherwise; the period in progress ends when it would have.
    /// A context that was unlimited has no budget to refill, so it starts with the new budget whole and its first run starts the period.
    /// A slice taken before and given back after may leave the remaining budget above a smaller new budget by what that slice did not use,
    /// until the next refill. The caller gets the old priority back, unlocks (`unlockConfigure`) and moves queued threads to the new one (Scheduler.relevel).
    static func configure(_ rec: UInt64, kind: SchedKind, priority: UInt64, quantum: UInt64, budget: UInt64, period: UInt64) -> UInt64? {
        guard valid(priority: priority, quantum: quantum, budget: budget, period: period) else { return nil }
        unsafe CoreWorld.lock(word(rec, wLock))
        let old = self.priority(rec), was = self.budget(rec)
        Crucible.writeWord(rec + wKind * 8, kind.rawValue); Crucible.writeWord(rec + wQuantum * 8, quantum)
        Crucible.writeWord(rec + wPeriod * 8, period)
        if budget == 0 {
            Crucible.writeWord(rec + wBudget * 8, 0)
        } else if was == 0 {                                                                // unlimited until now: the new budget, whole
            unsafe CoreWorld.store(word(rec, wRefill), 0, .release)
            unsafe CoreWorld.store(word(rec, wRemaining), budget, .release)
            Crucible.writeWord(rec + wBudget * 8, budget)
        } else {
            Crucible.writeWord(rec + wBudget * 8, budget)
            let left = remaining(rec)
            if left > Int64(budget) { _ = unsafe CoreWorld.fetchAdd(word(rec, wRemaining), UInt64(bitPattern: Int64(budget) - left), .acqRel) }   // relative: slices taken meanwhile still count
        }
        unsafe NativeWorld.store(Crucible.pointer(rec + wPriority * 8), priority, .seqCst)
        return old
    }
    static func unlockConfigure(_ rec: UInt64) { unsafe CoreWorld.unlock(word(rec, wLock)) }
}
