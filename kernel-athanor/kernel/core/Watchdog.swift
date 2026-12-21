// [BM] The watchdog (the stuck report): with `athanor.watchdog=SECONDS` on the command line, the first core's timer is also set for that many seconds
// after the program starts, and when it fires, once, the kernel reports what every thread is doing (src/Watchdog.swift), so that a machine that
// doesn't get anywhere says why. Off by default: it adds the one timer to core 0 only when asked for. The report is a function the kernel's own
// code hands in, as the core has no console.
//
// Lockup detection (design 07 §7, D14): a core that runs a thread takes its slice's tick; one that has not taken it `lockupGrace` past its slice's
// end has stopped (a device read that never completes stalls a core with no fault, and only the SBSA watchdog's reset ends it). While the system
// runs on more than one core, core 0 looks at every other core and core 1 at core 0, each once every `lockupPeriod`, its timer set for it. A core
// found stopped is reported once for that slice (word 360 of its scheduler record holds the slice end reported), by a function the kernel's own
// code hands in, which prints and keeps the report in the panic record before the watchdog resets the machine.
//
// The SBSA watchdog the loader armed is refreshed by core 0 once every `refreshPeriod`, its timer set for it, and only while no other core has
// stopped (`allTicking`): a stopped core is reported, and then the watchdog resets the machine. A stopped core 0 refreshes nothing. The refresh
// is the kernel's own function, handed in (`refreshing`); before it is handed in, and after the system's end, nothing refreshes it.

enum Watchdog {
    /// When the report is due (nanoseconds); 0 when it is off or has been made.
    nonisolated(unsafe) static var deadline: UInt64 = 0
    nonisolated(unsafe) static var report: (() -> Void)? = nil

    static let lockupGrace: UInt64 = 5_000_000_000, lockupPeriod: UInt64 = 1_000_000_000
    private static let wReported: UInt64 = 360
    /// When cores 0 and 1 look next (0: lockup detection is off).
    nonisolated(unsafe) private static var look0: UInt64 = 0
    nonisolated(unsafe) private static var look1: UInt64 = 0
    /// Reports a stopped core: the core, the thread it runs, and how long past its slice's end it is (ns).
    nonisolated(unsafe) static var lockupReport: ((Int, UInt64, UInt64) -> Void)? = nil
    static let refreshPeriod: UInt64 = 1_000_000_000
    /// When core 0 refreshes the SBSA watchdog next (0: it doesn't), and how.
    nonisolated(unsafe) private static var refreshAt: UInt64 = 0
    nonisolated(unsafe) private static var refresh: (() -> Void)? = nil

    /// The SBSA watchdog's refresh on (core 0, every `refreshPeriod`, while every other core takes its ticks) or off (nil).
    static func refreshing(_ refresh: (() -> Void)?) {
        unsafe self.refresh = refresh
        unsafe refreshAt = refresh == nil ? 0 : Crucible.nanoseconds() + refreshPeriod
    }

    /// Whether every core but 0 takes its ticks: none runs a thread `lockupGrace` or more past its slice's end. `current` and `sliceEnd` read a
    /// core's running thread and slice end.
    static func allTicking(now: UInt64, cores: Int, current: (Int) -> UInt64, sliceEnd: (Int) -> UInt64) -> Bool {
        var c = 1
        while c < cores {
            let end = sliceEnd(c)
            if current(c) != 0, end != 0, now > end, now - end >= lockupGrace { return false }
            c += 1
        }
        return true
    }

    static func arm(after seconds: UInt64, report: @escaping () -> Void) {
        guard seconds > 0 else { return }
        unsafe self.report = report
        unsafe deadline = Crucible.nanoseconds() + seconds * 1_000_000_000
    }

    /// Lockup detection on (more than one core) or off (`report` nil: the system's end, before the cores stop).
    static func watchLockups(_ report: ((Int, UInt64, UInt64) -> Void)?) {
        guard let report, Scheduler.coreCount > 1 else { unsafe look0 = 0; unsafe look1 = 0; unsafe lockupReport = nil; return }
        var c = 0
        while c < Scheduler.coreCount { Crucible.writeWord(Scheduler.rec(c) + wReported * 8, 0); c += 1 }
        unsafe lockupReport = report
        let first = Crucible.nanoseconds() + lockupPeriod
        unsafe look0 = first; unsafe look1 = first
    }

    /// When core `core`'s timer must fire for the watchdog, 0 for none.
    static func next(_ core: Int) -> UInt64 {
        var at: UInt64 = unsafe core == 0 ? deadline : 0
        let refreshDue = unsafe core == 0 ? refreshAt : 0
        if refreshDue != 0, at == 0 || refreshDue < at { at = refreshDue }
        let look = unsafe core == 0 ? look0 : core == 1 ? look1 : 0
        if look != 0, at == 0 || look < at { at = look }
        return at
    }

    /// `core`'s timer fired: the report, if it is due, and the look at the other cores, if that is.
    static func tick(_ core: Int) {
        let now = Crucible.nanoseconds()
        let due = unsafe deadline
        if core == 0, due != 0, now >= due {
            unsafe deadline = 0
            unsafe report?()
        }
        let refreshDue = unsafe core == 0 ? refreshAt : 0
        if refreshDue != 0, now >= refreshDue {
            unsafe refreshAt = now + refreshPeriod
            if allTicking(now: now, cores: Scheduler.coreCount, current: { Scheduler.current($0) }, sliceEnd: { Deadlines.sliceEnd($0) }) { unsafe refresh?() }
        }
        guard core <= 1 else { return }
        let look = unsafe core == 0 ? look0 : look1
        guard look != 0, now >= look else { return }
        if core == 0 { unsafe look0 = now + lockupPeriod } else { unsafe look1 = now + lockupPeriod }
        var c = 0
        while c < Scheduler.coreCount {
            if core == 0 ? c != 0 : c == 0, let late = stopped(c, now: now) { unsafe lockupReport?(c, Scheduler.current(c), late) }
            c += 1
        }
    }

    /// How far past its slice's end core `c` is, if it runs a thread and has not taken that slice's tick `lockupGrace` after it, and it was not
    /// reported for that slice already (then it is marked reported).
    static func stopped(_ c: Int, now: UInt64) -> UInt64? {
        let end = Deadlines.sliceEnd(c)
        guard Scheduler.current(c) != 0, end != 0, now > end, now - end >= lockupGrace else { return nil }
        let r = Scheduler.rec(c) + wReported * 8
        guard Crucible.readWord(r) != end else { return nil }
        Crucible.writeWord(r, end)
        return now - end
    }
}
