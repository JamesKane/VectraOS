// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import MutexLife
import Testing

/// Three threads take one mutex once each (lib/mutexlife/MutexLife.swift, the
/// file the kernel compiles), through the fast path and then the slow one.
/// Each operation on the word is its own step; the scheduler
/// lock is a word of its own, waited for on doorbell 0, so the fast paths
/// run between the steps of a slow one as they do on other CPUs. A blocked
/// thread waits on its own doorbell (2 + its number); doorbell 1 rings when
/// the word is freed (the kernel's waiter for a holder spins on that, or on
/// the holder appearing, which here is written in the step that took the
/// lock). Each doorbell's count is also kept in memory, read without a step
/// (a waiter that read it before a ring sees the ring at once). Thread 0
/// holds the lock from the start. The holder is read in the exchange's step
/// or, with `holderStep`, in one of its own; an unlock's read of the count
/// of threads in the slow path is a step (its changes aren't: `enterSlow`
/// says why). The queue's owner (the thread its waiters lend to) is kept as the
/// kernel keeps it (Sched/Inheritance.swift): set by `block` and `own`,
/// cleared by `wake`. Checked: never two holders; a waiter lends to a thread
/// that holds the lock or is letting it go (the holder it found, between
/// clearing the holder and its wakeup); whenever the scheduler lock is free,
/// so does the queue's owner; no thread ends owning the queue (the kernel
/// panics: "a thread exited holding a mutex"); and every thread gets the
/// lock.
enum OneMutex: MutexWorld {
    typealias Lock = Int
    typealias Thread = Int

    // Words: the lock word, holder + 1, the scheduler lock, the queue (three
    // slots and a count), how many hold it, each thread letting it go (1
    // from clearing the holder to its wakeup), the doorbells' counts, the
    // queue's owner + 1, and the count of threads in the slow path.
    static let word = 0, holderWord = 1, sched = 2, queue = 3, queued = 6, inside = 7, releasing = 8, rings = 11
    static let owner = 16, slow = 17
    static let words = 18
    static let threads = 3

    /// The protocol broken on purpose, for the checker to catch.
    enum Broken { case no, noWaiterCount }
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int>! = nil
    nonisolated(unsafe) static var broken = Broken.no
    /// Whether the holder is read in a step of its own, as the kernel reads
    /// it (after the exchange, under the scheduler lock), or in the
    /// exchange's step.
    nonisolated(unsafe) static var holderStep = false

    static func get(_ at: Int) -> Int {
        Checker.observe(UInt64(bitPattern: Int64(mem[at])))
        return mem[at]
    }

    static func exchange(_: Int, _ value: UInt32) -> UInt32 {
        Checker.step("exchange(\(value))")
        let old = get(word)
        mem[word] = Int(value)
        if value == 0 { ring(1) }  // freed: a waiter for the holder looks again
        return UInt32(old)
    }

    static func ring(_ bell: Int) {
        Checker.kernelAdd(bell)
        mem[rings + bell] += 1  // after: a waiter that read the old count wakes at once
    }

    static func rang(_ bell: Int) -> Int64 { Int64(mem[rings + bell]) }

    static func holder(_: Int) -> Int? {
        if holderStep { Checker.step("holder") }
        let value = get(holderWord)
        return value == 0 ? nil : value - 1
    }

    // No step of its own: the holder is written in the step that took or
    // lets go of the lock.
    static func setHolder(_: Int, _ thread: Int?) {
        if thread == nil { mem[releasing + mem[holderWord] - 1] = 1 }
        mem[holderWord] = thread.map { $0 + 1 } ?? 0
    }

    static func holderMark(_: Int) -> Int64 { rang(1) }
    static func awaitHolder(_: Int, after mark: Int64) { Checker.kernelWaitAbove(1, mark) }

    static func takeScheduler() {
        while true {
            let seen = rang(0)
            if get(sched) == 0 {
                mem[sched] = 1
                return
            }
            Checker.kernelWaitAbove(0, seen)
        }
    }

    static func dropScheduler() {
        checkOwner()
        mem[sched] = 0
        ring(0)
    }

    /// The thread the queue's waiters lend to holds the lock or is letting
    /// it go (and so will take the scheduler lock to wake one): checked
    /// whenever the scheduler lock is free.
    /// The checks read memory without observing it: what they read changes
    /// no thread's path, and observing it would split states.
    static func checkOwner() {
        let lender = mem[owner]
        guard lender != 0 else { return }
        Checker.expect(mem[holderWord] == lender || mem[releasing + lender - 1] == 1,
                       "the queue's owner neither holds the lock nor is letting it go")
    }

    // The count of threads in the slow path. The broken protocol keeps none.
    // Its changes take no step of their own: the add runs in the step of the
    // failed exchange before it, and the subtract in the step of the
    // exchange(2) that took the lock (the kernel's is under the scheduler
    // lock beside it). The only step either is moved past is an unlock's
    // read of the count (its own step), and a read there ends as a read
    // just before that step would: for the add, the thread has neither
    // marked the word nor queued, so a wake finds it at most retrying; for
    // the subtract, the wake waits for the scheduler lock, which the
    // taking thread holds until after both.
    static func enterSlow(_: Int) {
        if broken != .noWaiterCount { mem[slow] += 1 }
    }

    static func leaveSlow(_: Int) {
        if broken != .noWaiterCount { mem[slow] -= 1 }
    }

    static func inSlow(_: Int) -> Bool {
        Checker.step("slow?")
        return get(slow) != 0
    }

    static func scheduled<R>(_ body: () -> R) -> R {
        takeScheduler()
        let result = body()
        dropScheduler()
        return result
    }

    static func block(_: Int, _ me: Int, lendingTo owner: Int) {
        let seen = rang(2 + me)
        let count = mem[queued]
        mem[queue + count] = me
        mem[queued] = count + 1
        Checker.expect(mem[holderWord] == owner + 1 || mem[releasing + owner] == 1,
                       "a waiter lent to a thread that neither holds the lock nor is letting it go")
        mem[Self.owner] = owner + 1
        dropScheduler()
        Checker.kernelWaitAbove(2 + me, seen)
        takeScheduler()
    }

    /// As the kernel's: waiters still queued lend to `me`; with none, a
    /// stale owner is cleared.
    static func own(_: Int, _ me: Int) {
        mem[owner] = mem[queued] > 0 ? me + 1 : 0
    }

    /// As the kernel's: the queue stops lending to whoever it lent to.
    static func wake(_: Int, _: Int) {
        mem[owner] = 0
        let count = get(queued)
        guard count > 0 else { return }
        let first = mem[queue]
        for i in 1..<count { mem[queue + i - 1] = mem[queue + i] }
        mem[queued] = count - 1
        ring(2 + first)
    }

    /// Thread 0 holds the lock from the start (`reset`) and lets it go;
    /// the others take it.
    static func run(_ me: Int) {
        if me != 0, !MutexLife<OneMutex>.tryLock(0, me) { MutexLife<OneMutex>.lockSlow(0, me) }
        mem[inside] += 1
        Checker.expect(get(inside) == 1, "two threads hold the lock")
        Checker.step("critical section")
        mem[inside] -= 1
        if MutexLife<OneMutex>.unlockFast(0) { MutexLife<OneMutex>.wakeOne(0, me) }
        mem[releasing + me] = 0
        Checker.expect(mem[owner] != me + 1, "a thread ended owning the queue (exited holding a mutex)")
        if mem[sched] == 0 { checkOwner() }
    }
}

@Suite(.serialized) struct MutexModels {
    static func check(broken: OneMutex.Broken, holderStep: Bool) -> Checker.Result {
        OneMutex.broken = broken
        OneMutex.holderStep = holderStep
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: OneMutex.words * 8, alignment: 8)
        defer { region.deallocate() }
        OneMutex.mem = region.baseAddress!.assumingMemoryBound(to: Int.self)
        let model = Checker.Model(
            name: "the kernel mutex", regions: [region], counters: 2 + OneMutex.threads,
            reset: {
                for i in 0..<OneMutex.words { OneMutex.mem[i] = 0 }
                OneMutex.mem[OneMutex.word] = 1  // thread 0's
                OneMutex.mem[OneMutex.holderWord] = 1
            },
            threads: (0..<OneMutex.threads).map { me in { OneMutex.run(me) } },
            final: { done, _ in
                done.allSatisfy { $0 } ? nil : "a thread never got the lock (a lost wakeup)"
            })
        return Checker.check(model)
    }

    /// The holder read in the exchange's step: 105971 states, about 20 s in
    /// a debug build. Read in a step of its own (`holderStep`), the same
    /// check passes over 1147559 states in about 190 s of a release build,
    /// too long for the suite; the broken protocol below runs with it.
    @Test func everyThreadGetsItAlone() {
        let result = Self.check(broken: .no, holderStep: false)
        #expect(result.ok, "\(result.failure ?? "")")
    }

    /// Without the count, an exchange(1) that found 2 hides the waiters
    /// from an unlock between it and its exchange(2), and a waiter that read
    /// the holder after a fast-path taker came in lends to it: either way
    /// an unlock sees 1 and wakes no one, and the queue still lends to the
    /// thread that let go.
    @Test func anUnlockThatCountsNoWaitersLeavesTheQueueOwned() {
        let failure = Self.check(broken: .noWaiterCount, holderStep: true).failure ?? ""
        #expect(failure.contains("owner") || failure.contains("owning"),
                "no count of waiters: no stale owner found \(failure)")
    }
}
