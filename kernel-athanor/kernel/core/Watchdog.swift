// [BM] The watchdog (the stuck report): with `athanor.watchdog=SECONDS` on the command line, the first core's timer is also set for that many seconds
// after the program starts, and when it fires, once, the kernel reports what every thread is doing (src/Watchdog.swift), so that a machine that
// doesn't get anywhere says why. Off by default: it adds the one timer to core 0 only when asked for. The report is a function the kernel's own
// code hands in, as the core has no console.

enum Watchdog {
    /// When the report is due (nanoseconds); 0 when it is off or has been made.
    nonisolated(unsafe) static var deadline: UInt64 = 0
    nonisolated(unsafe) static var report: (() -> Void)? = nil

    static func arm(after seconds: UInt64, report: @escaping () -> Void) {
        guard seconds > 0 else { return }
        unsafe self.report = report
        unsafe deadline = Crucible.nanoseconds() + seconds * 1_000_000_000
    }

    /// When core `core`'s timer must fire for the watchdog, 0 for none.
    static func next(_ core: Int) -> UInt64 { unsafe core == 0 ? deadline : 0 }

    /// `core`'s timer fired: the report, if it is due.
    static func tick(_ core: Int) {
        guard core == 0, unsafe deadline != 0, unsafe Crucible.nanoseconds() >= deadline else { return }
        unsafe deadline = 0
        unsafe report?()
    }
}
