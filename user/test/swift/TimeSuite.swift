import CroiRuntime

/// Time: the monotonic clock, which a program reads from the CPU's counter
/// with no call.
enum TimeSuite {
    static func run() {
        rising()
        agreeing()
        print("swift: time passed")
    }

    /// It never goes back.
    static func rising() {
        var last = td_monotonic()
        var back = false
        for _ in 0..<1000 {
            let now = td_monotonic()
            if now < last { back = true }
            last = now
        }
        check(!back, "the clock never goes back")
    }

    /// It is the kernel's, which judges a wait's deadline: one the kernel
    /// says has passed has passed here too.
    static func agreeing() {
        var word: UInt32 = 0
        for _ in 0..<20 {
            let deadline = td_monotonic() + 100_000
            var status: Int32 = 0
            while status == 0 { status = unsafe td_futex_wait(&word, 0, deadline) }
            check(Int64(status), is: -21, "a wait ends at its deadline")
            check(td_monotonic() >= deadline, "which has passed on this clock")
        }
    }
}
