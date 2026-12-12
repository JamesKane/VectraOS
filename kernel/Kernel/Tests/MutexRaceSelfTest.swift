import CKernel
import Synchronization

/// A `tryLock` whose exchange(1) finds 2 has hidden the waiters until its
/// exchange(2) marks them again. An unlock between the two sees 1: without
/// the count of threads in the slow path it woke no one, and the queue kept
/// lending to the thread that let go, which then exited holding it ("sched:
/// a thread exited holding a mutex", amd64's boot-baseline and rv64's
/// boot-smoke).
///
/// The test puts the unlock there. H, on CPU 1, holds the Mutex; W, on CPU
/// 1, blocks on it, lending to H; T, on CPU 0, calls `tryLock` with the hook
/// (`MutexRaces`) armed, which, between the two exchanges, tells H to let go
/// and waits until the word is 0. H then checks that it owns no queue. T
/// spins with interrupts masked only until H's exchange, and nothing H does
/// before it needs CPU 0. Mechanisms, no timing. Needs two CPUs.
enum MutexRaceSelfTest {
    private static let held = Atomic<Bool>(false)
    private static let release = Atomic<Bool>(false)
    private static let letGo = Atomic<Bool>(false)
    private static let mutex = Mutex()

    static func run(_ console: Uart) {
        guard Smp.count > 1 else {
            console.write("  mrace: one CPU: an unlock between tryLock's exchanges not run\n")
            return
        }
        held.store(false, ordering: .relaxed)
        release.store(false, ordering: .relaxed)
        letGo.store(false, ordering: .relaxed)
        let holder = spawnOrPanic("mutex race self-test: spawn", "mutex-holder", cpu: 1, holderEntry, 0)
        while !held.load(ordering: .acquiring) { Scheduler.yield() }
        let waiter = spawnOrPanic("mutex race self-test: spawn", "mutex-waiter", cpu: 1, waiterEntry, 0)
        while mutex.waiters != 1 { Scheduler.sleep(until: Clock.now() + 100_000) }
        let taker = spawnOrPanic("mutex race self-test: spawn", "mutex-taker", cpu: 0, takerEntry, 0)
        let codes = (taker.join(), holder.join(), waiter.join())
        guard codes == (0, 0, 0) else {
            console.write("  mrace: failed: taker ")
            console.write(decimal: UInt64(codes.0))
            console.write(", holder ")
            console.write(decimal: UInt64(codes.1))
            console.write("\n")
            panic("mutex race self-test: a check failed")
        }
        console.write("  mrace: an unlock between tryLock's exchange(1) and exchange(2) still wakes a waiter, ")
        console.write("and the thread that let go owns no queue\n")
    }

    /// Holds the Mutex until the hook says, then lets go: it must own no
    /// queue after (the exit would panic).
    private static let holderEntry: Thread.Entry = { _ in
        mutex.lock()
        held.store(true, ordering: .releasing)
        while !release.load(ordering: .acquiring) { Scheduler.yield() }
        mutex.unlock()
        // Judged before the taker may unlock: its wake would clear the owner.
        let me = Scheduler.current
        let owns = Scheduler.locked { me.pointee.ownedQueues != nil }
        if owns { Scheduler.dropOwnership() }  // to report rather than panic at the exit
        letGo.store(true, ordering: .releasing)
        return owns ? 1 : 0
    }

    private static let waiterEntry: Thread.Entry = { _ in
        mutex.withLock {}
        return 0
    }

    /// One `tryLock` with the hook armed. The woken waiter may take the
    /// lock first; either way the hook must have run once.
    private static let takerEntry: Thread.Entry = { _ in
        MutexRaces.arm(Scheduler.current)
        let took = mutex.tryLock()
        let fired = MutexRaces.disarm()
        if took {
            while !letGo.load(ordering: .acquiring) { Scheduler.yield() }
            mutex.unlock()
        }
        return fired == 1 ? 0 : 2
    }

    /// The hook's work, with interrupts masked between the exchanges: have
    /// the holder let go, and wait for its exchange(0).
    static func between(_ lock: MutexPointer) {
        release.store(true, ordering: .releasing)
        while lock.pointee.word.load(ordering: .acquiring) != 0 { arch_spin_pause() }
    }
}

/// The hook in `KernelMutex.exchange`, run when an exchange(1) found 2,
/// armed for one thread by MutexRaceSelfTest. Release builds have an empty
/// one (Release/Stages.swift).
enum MutexRaces {
    private static let thread = Atomic<UInt64>(0)
    private static let fired = Atomic<Int>(0)

    static func arm(_ thread: ThreadPointer) {
        fired.store(0, ordering: .relaxed)
        Self.thread.store(thread.address, ordering: .relaxed)
    }

    static func disarm() -> Int {
        thread.store(0, ordering: .relaxed)
        return fired.load(ordering: .relaxed)
    }

    static func hidWaiters(_ lock: MutexPointer) {
        let armed = thread.load(ordering: .relaxed)
        guard armed != 0, armed == Scheduler.current.address else { return }
        thread.store(0, ordering: .relaxed)  // once
        fired.wrappingAdd(1, ordering: .relaxed)
        MutexRaceSelfTest.between(lock)
    }
}
