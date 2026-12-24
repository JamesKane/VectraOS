import CroiRuntime
import Synchronization

/// Waiting on a word (td_futex_wait and td_futex_wake over addr_wait and
/// addr_wake): what a wait answers at once, a wake that ends one waiter and
/// no more, and deadlines past any timer. A wait has no owner to lend its
/// priority to (addr_wait refuses one), so nothing here is of inheritance.
enum FutexSuite {
    static func run() {
        basics()
        wakeCount()
        farDeadlines()
        print("swift: futex passed")
    }

    static let badState: Int64 = -20, timedOut: Int64 = -21, badAddress: Int64 = -10

    static func basics() {
        let word = UnsafeMutablePointer<UInt32>.allocate(capacity: 2)
        unsafe word.initialize(repeating: 0, count: 2)
        check(Int64(unsafe td_futex_wait(word, 1, Int64.max)), is: badState, "a word that isn't the value expected")
        check(Int64(unsafe td_futex_wait(word, 0, td_monotonic())), is: timedOut, "a deadline passed")
        check(Int64(unsafe td_futex_wait(word, 0, 0)), is: timedOut, "a deadline of 0 passed long ago")
        check(Int64(unsafe td_futex_wait(word, 0, -5)), is: timedOut, "and one before it")
        let odd = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(bitPattern: word) + 1)!
        check(Int64(unsafe td_futex_wait(odd, 0, td_monotonic())), is: badAddress, "a misaligned word")
        check(unsafe td_ath_addr_wake(word, 10) == 0, "waking nobody")
        unsafe word.deallocate()
    }

    @safe struct Waiter {
        var word: UnsafeMutablePointer<UInt32>
        var deadline: Int64
        var result: Int32 = 1
    }

    static let wait: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? = { argument in
        let waiter = unsafe argument!.assumingMemoryBound(to: Waiter.self)
        unsafe waiter.pointee.result = td_futex_wait(waiter.pointee.word, 0, waiter.pointee.deadline)
        return nil
    }

    /// Wakes at most `count` on `word` until somebody was asleep there: how
    /// many woke. The kernel says, so nothing here guesses when a thread
    /// has gone to sleep.
    static func wake(_ word: UnsafeMutablePointer<UInt32>, _ count: UInt64) -> UInt64 {
        while true {
            let woken = unsafe td_ath_addr_wake(word, count)
            if woken != 0 { return woken }
            _ = sched_yield()
        }
    }

    /// Two waiters: each wake of one ends one of them.
    static func wakeCount() {
        let word = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        unsafe word.initialize(to: 0)
        let waiters = UnsafeMutablePointer<Waiter>.allocate(capacity: 2)
        var threads = InlineArray<2, pthread_t>(repeating: 0)
        for i in 0..<2 {
            unsafe (waiters + i).initialize(to: Waiter(word: word, deadline: Int64.max))
            check(unsafe pthread_create(&threads[i], nil, wait, waiters + i) == 0, "a waiter")
        }
        check(unsafe wake(word, 1) == 1, "a wake of one wakes one")
        check(unsafe wake(word, 1) == 1, "and the next the other")
        for i in 0..<2 { check(unsafe pthread_join(threads[i], nil) == 0, "a waiter ends") }
        check(unsafe waiters.pointee.result == 0 && (waiters + 1).pointee.result == 0, "both were woken")
        check(unsafe td_ath_addr_wake(word, 10) == 0, "and nobody is left")
        unsafe waiters.deallocate()
        unsafe word.deallocate()
    }

    /// A wait whose deadline is centuries out is a wait like any other:
    /// the timer it arms must not wrap or run past what the hardware takes.
    static func farDeadlines() {
        for shift in 0..<2 {
            let word = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
            unsafe word.initialize(to: 0)
            let state = UnsafeMutablePointer<Waiter>.allocate(capacity: 1)
            unsafe state.initialize(to: Waiter(word: word, deadline: (Int64.max - 1) >> shift))
            var thread: pthread_t = 0
            check(unsafe pthread_create(&thread, nil, wait, state) == 0, "a waiter with a far deadline")
            check(unsafe wake(word, 1) == 1, "it sleeps, and is woken")
            check(unsafe pthread_join(thread, nil) == 0, "and ends")
            check(Int64(unsafe state.pointee.result), is: 0, "woken, not timed out")
            unsafe state.deallocate()
            unsafe word.deallocate()
        }
    }
}
