import CKernel
import Synchronization

/// A Mutex's debug check (`checkMayBlock`) reads this CPU's count of held
/// SpinLocks. Read with interrupts on, the thread could be moved between
/// reading its CPU's record and reading the count, and judge the CPU it
/// left, where another thread may by then hold a SpinLock: a false "mutex:
/// taken under a spinlock" (boot-crash on arm64, under the parallel suite).
///
/// The test makes that move happen at that point: its thread, on CPU A,
/// takes a Mutex; the hook between the two reads moves it to CPU C and has
/// a thread pinned to A take a SpinLock and hold it. With the reads masked
/// the hook finds interrupts off and moves nothing, and the lock is taken;
/// with them on, the check reads A's count and panics. Mechanisms, no
/// timing. Needs two CPUs.
enum MutexCheckSelfTest {
    private static let go = Atomic<Bool>(false)
    private static let holding = Atomic<Bool>(false)
    private static let release = Atomic<Bool>(false)
    private static let spin = SpinLock()
    private static let mutex = Mutex()
    nonisolated(unsafe) private static var cpus: (from: Int, to: Int) = (0, 0)

    static func run(_ console: Uart) {
        guard Smp.count > 1 else {
            console.write("  mcheck: one CPU: a Mutex's debug check across a move not run\n")
            return
        }
        go.store(false, ordering: .relaxed)
        holding.store(false, ordering: .relaxed)
        release.store(false, ordering: .relaxed)
        cpus = (0, 1)
        let helper = spawnOrPanic("mutex check self-test: spawn", "spin-holder", cpu: cpus.from, helperEntry, 0)
        let taker = spawnOrPanic("mutex check self-test: spawn", "mutex-taker", cpu: cpus.from, takerEntry, 0)
        let code = taker.join()
        go.store(true, ordering: .releasing)
        release.store(true, ordering: .releasing)
        _ = helper.join()
        guard code == 0 else {
            console.write("  mcheck: failed check ")
            console.write(decimal: UInt64(code))
            console.write("\n")
            panic("mutex check self-test: a check failed")
        }
        console.write("  mcheck: a Mutex's debug check reads its CPU's SpinLock count with interrupts masked, ")
        console.write("so a move between the reads can't judge another CPU\n")
    }

    /// Takes the Mutex with the hook armed for this thread.
    private static let takerEntry: Thread.Entry = { _ in
        MutexChecks.arm(Scheduler.current)
        mutex.withLock {}
        let masked = MutexChecks.disarm()
        // The hook ran, and found the reads masked (no move happened).
        return masked == 1 ? 0 : 1
    }

    /// Pinned to the taker's first CPU: once told, holds a SpinLock there
    /// until released.
    private static let helperEntry: Thread.Entry = { _ in
        while !go.load(ordering: .acquiring) { Scheduler.yield() }
        spin.withLock {
            holding.store(true, ordering: .releasing)
            while !release.load(ordering: .acquiring) { arch_spin_pause() }
        }
        return 0
    }

    /// The hook's work, between the check's two reads: with interrupts on,
    /// move to the other CPU and have the helper take its SpinLock on this
    /// one; with them masked, nothing can move.
    static func between() -> Bool {
        guard arch_interrupts_enabled() else { return true }
        let me = Scheduler.current
        Scheduler.applyProfile(me, weight: nil, context: nil, affinity: 1 << UInt64(cpus.to))
        while Int(Cpu.current) != cpus.to { Scheduler.sleep(until: Clock.now() + 100_000) }
        go.store(true, ordering: .releasing)
        while !holding.load(ordering: .acquiring) { arch_spin_pause() }
        return false
    }
}

/// The hook in a Mutex's debug check (Sched/Mutex.swift), armed for one
/// thread by MutexCheckSelfTest. Debug builds only, as the check is.
enum MutexChecks {
    private static let thread = Atomic<UInt64>(0)
    private static let masked = Atomic<Int>(0)

    static func arm(_ thread: ThreadPointer) {
        masked.store(0, ordering: .relaxed)
        Self.thread.store(thread.address, ordering: .relaxed)
    }

    /// How many times the hook ran with interrupts masked since `arm`.
    static func disarm() -> Int {
        thread.store(0, ordering: .relaxed)
        return masked.load(ordering: .relaxed)
    }

    static func betweenReads() {
        let armed = thread.load(ordering: .relaxed)
        guard armed != 0, armed == Scheduler.current.address else { return }
        thread.store(0, ordering: .relaxed)  // once
        if MutexCheckSelfTest.between() { masked.wrappingAdd(1, ordering: .relaxed) }
    }
}
