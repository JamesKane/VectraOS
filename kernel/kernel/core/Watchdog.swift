// [BM] The watchdog (the stuck report): with `athanor.watchdog=SECONDS` on the command line, the first core's timer is also set for that many seconds
// after the program starts, and when it fires, once, the kernel reports what every thread is doing (src/Watchdog.swift), so that a machine that
// doesn't get anywhere says why. Off by default: it adds the one timer to core 0 only when asked for. The report is a function the kernel's own
// code hands in, as the core has no console.
//
// Lockup detection (design 07 §7, D14): a core that runs a thread takes its slice's tick; one that has not taken it `lockupGrace` past its slice's
// end has stopped (a device read that never completes stalls a core with no fault, and only the SBSA watchdog's reset ends it). A core that ends a
// domain (`Domain.reap`) takes no tick however long that is, and mostly runs no thread: it counts its steps instead (`step`: a hold of the
// domain's lock, a frame freed, a handle closed, a kind of object looked through, each bounded work), and has stopped if the count stays the same
// for `lockupGrace`. So a reap of any length that goes on is not reported, and one that waits for ever is. While the system
// runs on more than one core, core 0 looks at every other core and core 1 at core 0, each once every `lockupPeriod`, its timer set for it. A core
// found stopped is reported once for that slice or step (word 360 of its scheduler record holds the time it is silent from, as reported), by a
// function the kernel's own code hands in, which prints and keeps the report in the panic record before the watchdog resets the machine.
//
// The SBSA watchdog the loader armed is refreshed by core 0 once every `refreshPeriod`, its timer set for it, and only while no other core has
// stopped (`allTicking`): a stopped core is reported, and then the watchdog resets the machine. A stopped core 0 refreshes nothing. The refresh
// is the kernel's own function, handed in (`refreshing`); before it is handed in, and after the system's end, nothing refreshes it.

enum Watchdog {
    /// When the report is due (nanoseconds); 0 when it is off or has been made.
    nonisolated(unsafe) static var deadline: UInt64 = 0
    nonisolated(unsafe) static var report: (@convention(c) () -> Void)? = nil

    static let lockupGrace: UInt64 = 5_000_000_000, lockupPeriod: UInt64 = 1_000_000_000
    private static let wReported: UInt64 = 360
    // The core's own: the domain it is ending (its record, 0 none) and its steps, which only grow. The one core's that looks at it: the steps it
    // saw last, and when it first saw them.
    private static let wReaping: UInt64 = 361, wSteps: UInt64 = 362, wSeen: UInt64 = 363, wSince: UInt64 = 364
    /// When cores 0 and 1 look next (0: lockup detection is off).
    nonisolated(unsafe) private static var look0: UInt64 = 0
    nonisolated(unsafe) private static var look1: UInt64 = 0
    /// Reports a stopped core: the core, the thread it runs (0 none), the domain it is ending (its record, 0 none), and how long it is silent: since
    /// its slice's end, or since its last step was seen (ns).
    nonisolated(unsafe) static var lockupReport: (@convention(c) (Int, UInt64, UInt64, UInt64) -> Void)? = nil
    static let refreshPeriod: UInt64 = 1_000_000_000
    /// When core 0 refreshes the SBSA watchdog next (0: it doesn't), and how.
    nonisolated(unsafe) private static var refreshAt: UInt64 = 0
    nonisolated(unsafe) private static var refresh: (@convention(c) () -> Void)? = nil

    /// The SBSA watchdog's refresh on (core 0, every `refreshPeriod`, while every other core takes its ticks) or off (nil).
    static func refreshing(_ refresh: (@convention(c) () -> Void)?) {
        unsafe self.refresh = refresh
        unsafe refreshAt = refresh == nil ? 0 : Crucible.nanoseconds() + refreshPeriod
    }

    /// This core begins to end domain `rec`, or, with 0, has done with it. The one it was at before, for a caller inside another's reap to put back.
    /// The step comes before the domain: who sees the new domain sees a step it has not seen before.
    @discardableResult
    static func reaping(_ rec: UInt64) -> UInt64 {
        let c = Crucible.currentCore
        guard c < Scheduler.coreCount else { return 0 }                      // a test, before there are cores
        let r = Scheduler.rec(c), was = Crucible.readWord(r + wReaping * 8)
        Crucible.writeWord(r + wSteps * 8, Crucible.readWord(r + wSteps * 8) &+ 1)
        unsafe NativeWorld.store(Crucible.pointer(r + wReaping * 8), rec, .release)
        return was
    }

    /// A step of the reap this core is at, if it is at one.
    static func step() {
        let c = Crucible.currentCore
        guard c < Scheduler.coreCount else { return }
        let r = Scheduler.rec(c)
        if Crucible.readWord(r + wReaping * 8) != 0 { Crucible.writeWord(r + wSteps * 8, Crucible.readWord(r + wSteps * 8) &+ 1) }
    }

    /// The domain core `c` is ending (its record), 0 for none.
    static func ending(_ c: Int) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(Scheduler.rec(c) + wReaping * 8), .acquire) }

    /// Since when core `c` is silent, 0 if nothing is due from it (it is idle): its slice's end if it runs a thread, or the time its steps were first
    /// seen where they are, if it ends a domain or if that is later. Only the core that looks at `c` calls it, once a second: 0 at the others, 1 at 0.
    static func silentFrom(_ c: Int, now: UInt64) -> UInt64 {
        let r = Scheduler.rec(c), rec = ending(c), steps = Crucible.readWord(r + wSteps * 8)
        if steps != Crucible.readWord(r + wSeen * 8) { Crucible.writeWord(r + wSeen * 8, steps); Crucible.writeWord(r + wSince * 8, now) }
        let since = Crucible.readWord(r + wSince * 8), end = Deadlines.sliceEnd(c)
        if Scheduler.current(c) != 0, end != 0 { return max(end, since) }     // a thread that ended a domain: its tick comes when the kernel is left
        return rec != 0 ? since : 0
    }

    /// Whether a core silent from `from` (0: nothing is due from it) has stopped.
    static func isLate(_ from: UInt64, now: UInt64) -> Bool { from != 0 && now > from && now - from >= lockupGrace }

    /// Whether no core but 0 has stopped. `silentFrom` says since when a core is silent.
    static func allTicking(now: UInt64, cores: Int, silentFrom: (Int) -> UInt64) -> Bool {
        var c = 1, all = true
        while c < cores {
            if isLate(silentFrom(c), now: now) { all = false }                                                // each is looked at, whatever another says
            c += 1
        }
        return all
    }

    static func arm(after seconds: UInt64, report: @escaping @convention(c) () -> Void) {
        guard seconds > 0 else { return }
        unsafe self.report = report
        unsafe deadline = Crucible.nanoseconds() + seconds * 1_000_000_000
    }

    /// Lockup detection on (more than one core) or off (`report` nil: the system's end, before the cores stop).
    static func watchLockups(_ report: (@convention(c) (Int, UInt64, UInt64, UInt64) -> Void)?) {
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
            if allTicking(now: now, cores: Scheduler.coreCount, silentFrom: { silentFrom($0, now: now) }) { unsafe refresh?() }
        }
        guard core <= 1 else { return }
        let look = unsafe core == 0 ? look0 : look1
        guard look != 0, now >= look else { return }
        if core == 0 { unsafe look0 = now + lockupPeriod } else { unsafe look1 = now + lockupPeriod }
        var c = 0
        while c < Scheduler.coreCount {
            if core == 0 ? c != 0 : c == 0, let late = stopped(c, now: now) { unsafe lockupReport?(c, Scheduler.current(c), ending(c), late) }
            c += 1
        }
    }

    /// How long core `c` is silent, if it has stopped and was not reported for that slice or step already (then it is marked reported).
    static func stopped(_ c: Int, now: UInt64) -> UInt64? {
        let from = silentFrom(c, now: now), r = Scheduler.rec(c) + wReported * 8
        guard isLate(from, now: now), Crucible.readWord(r) != from else { return nil }
        Crucible.writeWord(r, from)
        return now - from
    }
}
