import CKernel
import Synchronization

/// A kernel mutex with priority inheritance (Zircon's kernel Mutex; D221):
/// a blocking lock whose waiters lend their priority to the holder.
///
/// One word changed only by exchange (lib/mutexlife/MutexLife.swift, the
/// protocol its model check explores): taking a free lock and letting go of
/// one nobody waits for never touch the scheduler lock. A lock that is held
/// is waited for on its queue, lending to the holder; unlocking wakes the
/// first waiter (the highest priority's), which takes the lock again as any
/// caller would, so a thread taking it just then may go first. Threads in
/// the slow path are counted, and an unlock that finds the count above 0
/// wakes too: the word can read 1 with waiters queued.
/// The holder stays preemptible, and interrupts stay on: no CPU waits for
/// it with them masked, so it may wait for a TLB shootdown.
///
/// A lock made with `pinsHolder` keeps its holder on its CPU while held
/// (an address space's: KernelTlb invalidates on `Cpu.current` and waits
/// there). Recursion and deadlock cycles panic. Not for interrupt context,
/// nor under a SpinLock: debug builds panic either way.
struct Mutex: ~Copyable {
    let state: MutexPointer

    /// The kernel's own: panics when there is no memory.
    init() {
        guard let state = MutexState.allocate(pinsHolder: false) else { panic("mutex: out of memory") }
        self.state = state
    }

    /// One a user call makes (an IOMMU domain's): nil when there is no
    /// memory.
    init?(fallible: ()) {
        guard let state = MutexState.allocate(pinsHolder: false) else { return nil }
        self.state = state
    }

    /// One that pins its holder to its CPU (`pinsHolder`), for an address
    /// space a user call makes: nil when there is no memory.
    init?(pinningHolder: ()) {
        guard let state = MutexState.allocate(pinsHolder: true) else { return nil }
        self.state = state
    }

    func lock() { state.lock() }
    /// One attempt that never blocks (a fault taken with interrupts
    /// masked): true if the lock is held now.
    func tryLock() -> Bool { state.tryLock() }
    func unlock() { state.unlock() }

    func withLock<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R { try state.withLock(body) }

    /// `withLock`, or when `waiting` is false one attempt: nil if the
    /// lock was held.
    func withLock<R>(waiting: Bool, _ body: () -> R) -> R? {
        if waiting { lock() } else if !tryLock() { return nil }
        let result = body()
        unlock()
        return result
    }

    /// The holder, if any (racy unless the caller is it).
    var owner: ThreadPointer? { KernelMutex.holder(state) }
    var waiters: Int { Scheduler.locked { state.pointee.queue.pointee.count } }
    /// Whether the running thread holds it.
    var isHeldByCurrentThread: Bool { state.pointee.holder.load(ordering: .relaxed) == Scheduler.current.address }

    /// No scheduler lock: the last reference may go anywhere, that lock's
    /// holder included.
    deinit { state.free() }
}

/// A Mutex's state, at a fixed address on the heap.
struct MutexState: ~Copyable {
    /// 0 free, 1 held, 2 held and maybe waited for: changed by exchange only.
    let word = Atomic<UInt32>(0)
    /// How many threads are in the slow path (`lockSlow`): changed by
    /// wrappingAdd and wrappingSubtract only.
    let slow = Atomic<UInt32>(0)
    /// The holder's ThreadPointer, or 0: written by the holder.
    let holder = Atomic<UInt64>(0)
    /// Its waiters, lending to `queue.owner` (scheduler lock).
    let queue: QueuePointer
    let pinsHolder: Bool

    static func allocate(pinsHolder: Bool) -> MutexPointer? {
        guard let queue = QueuePointer.tryAllocate() else { return nil }
        guard let raw = unsafe heap.allocate(size: MemoryLayout<MutexState>.size,
                                             alignment: max(16, MemoryLayout<MutexState>.alignment)) else {
            queue.deallocate()
            return nil
        }
        unsafe raw.bindMemory(to: MutexState.self, capacity: 1)
            .initialize(to: MutexState(queue: queue, pinsHolder: pinsHolder))
        return MutexPointer(address: UInt64(UInt(bitPattern: raw)))
    }
}

typealias MutexPointer = Record<MutexState>

extension Record where Pointee == MutexState {
    /// A Mutex's lock, for one whose state is kept elsewhere (a VMO's
    /// size lock, made on first use).
    func lock() {
        #if CROI_DEBUG
        checkMayBlock()
        #endif
        guard !take() else { return }
        MutexLife<KernelMutex>.lockSlow(self, Scheduler.current)
    }

    func tryLock() -> Bool { take() }

    /// The fast path, with interrupts masked so the holder is published,
    /// and pinned, before this thread can be preempted.
    private func take() -> Bool {
        let saved = arch_interrupts_save()
        let took = MutexLife<KernelMutex>.tryLock(self, Scheduler.current)
        arch_interrupts_restore(saved)
        return took
    }

    func unlock() {
        let saved = arch_interrupts_save()
        let me = Scheduler.current
        guard pointee.holder.load(ordering: .relaxed) == me.address else {
            panic("mutex: unlocked by a thread that doesn't hold it")
        }
        let waited = MutexLife<KernelMutex>.unlockFast(self)
        arch_interrupts_restore(saved)
        if waited { MutexLife<KernelMutex>.wakeOne(self, me) }
    }

    func withLock<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
        lock()
        do {
            let result = try body()
            unlock()
            return result
        } catch {
            unlock()
            throw error
        }
    }

    #if CROI_DEBUG
    /// Refused whether or not it would have to wait this time: under a
    /// SpinLock, or with interrupts masked once other CPUs take IPIs.
    /// The CPU's record and its count are read with interrupts masked: with
    /// them on, the thread could be moved between the two reads and read
    /// the count of the CPU it left, where another thread may now hold a
    /// SpinLock (a false panic, seen under load in boot-crash). With them
    /// on, this thread holds no SpinLock anyway: a SpinLock masks them.
    private func checkMayBlock() {
        let enabled = arch_interrupts_enabled()
        let saved = arch_interrupts_save()
        let percpu = Cpu.here
        MutexChecks.betweenReads()  // a self-test's (MutexCheckSelfTest)
        let held = percpu.pointee.spinLocksHeld
        let number = Int(percpu.pointee.number)
        arch_interrupts_restore(saved)
        if held != 0 { panic("mutex: taken under a spinlock") }
        if !enabled, Ipi.otherReadyCpus > 0, Ipi.isReady(number) {
            panic("mutex: taken with interrupts masked")
        }
    }
    #endif

    /// Frees an unheld lock. No scheduler lock: the last reference to what
    /// holds it may go anywhere, that lock's holder included.
    func free() {
        guard pointee.word.load(ordering: .relaxed) == 0, pointee.queue.pointee.isEmpty else {
            panic("mutex: destroyed while held")
        }
        pointee.queue.deallocate()
        unsafe heap.free(UnsafeMutableRawPointer(bitPattern: UInt(address))!)
    }
}

/// MutexLife's world: this kernel's threads and scheduler.
enum KernelMutex: MutexWorld {
    static func exchange(_ lock: MutexPointer, _ value: UInt32) -> UInt32 {
        // Sequentially consistent: the unlock's exchange(0) is followed by
        // its read of `slow`, and a waiter's count by its exchange(2).
        let old = lock.pointee.word.exchange(value, ordering: .sequentiallyConsistent)
        if value == 1, old == 2 { MutexRaces.hidWaiters(lock) }  // a self-test's (MutexRaceSelfTest)
        return old
    }

    static func holder(_ lock: MutexPointer) -> ThreadPointer? {
        let address = lock.pointee.holder.load(ordering: .acquiring)
        return address == 0 ? nil : ThreadPointer(address: address)
    }

    /// Interrupts masked (the fast paths) or the scheduler lock held: the
    /// thread can't move between taking the lock and being pinned.
    static func setHolder(_ lock: MutexPointer, _ thread: ThreadPointer?) {
        if let thread {
            lock.pointee.holder.store(thread.address, ordering: .relaxed)
            if lock.pointee.pinsHolder { thread.pointee.migrateDisabled += 1 }
        } else {
            if lock.pointee.pinsHolder, let old = holder(lock) { old.pointee.migrateDisabled -= 1 }
            lock.pointee.holder.store(0, ordering: .relaxed)
        }
    }

    static func holderMark(_: MutexPointer) -> Int64 { 0 }

    /// The holder is published within an interrupts-masked window on its
    /// CPU, so this spin is short.
    static func awaitHolder(_ lock: MutexPointer, after _: Int64) {
        while lock.pointee.word.load(ordering: .relaxed) != 0, lock.pointee.holder.load(ordering: .relaxed) == 0 {
            arch_spin_pause()
        }
    }

    static func scheduled<R>(_ body: () -> R) -> R { Scheduler.locked(body) }

    static func block(_ lock: MutexPointer, _ me: ThreadPointer, lendingTo owner: ThreadPointer) {
        Scheduler.waitForMutex(lock.pointee.queue, me, lendingTo: owner)
    }

    static func own(_ lock: MutexPointer, _ me: ThreadPointer) {
        Scheduler.ownMutex(lock.pointee.queue, me)
    }

    static func wake(_ lock: MutexPointer, _ me: ThreadPointer) {
        Scheduler.wakeMutexWaiter(lock.pointee.queue, me)
    }

    static func enterSlow(_ lock: MutexPointer) {
        lock.pointee.slow.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    static func leaveSlow(_ lock: MutexPointer) {
        lock.pointee.slow.wrappingSubtract(1, ordering: .sequentiallyConsistent)
    }

    static func inSlow(_ lock: MutexPointer) -> Bool {
        lock.pointee.slow.load(ordering: .sequentiallyConsistent) != 0
    }
}
