// SPDX-License-Identifier: BSD-3-Clause

// The machine's load, read from the support page the kernel keeps (no call): how long each core has run a thread, and the frames in all and free.
// A reading of one core gives the nanoseconds it has run threads up to now; the load over an interval is the difference of two readings over the
// time between them. Memory is counted by the kernel about every quarter second.
import Synchronization

public enum Load {
    private static let page = supportPage

    /// The cores the kernel reports (the support page's).
    public static var cores: Int { Int(min(load64(page + 8), 16)) }

    /// Nanoseconds core `core` has spent running threads, as of now (counter time). Zero for a core the kernel does not report.
    /// Every word is read with an atomic load (`ath_load64`): another core's kernel writes them while this reads, and a plain load in the
    /// retry loop let the compiler test the odd sequence it read once forever (a reader that met a write in progress spun at EL0 for good).
    public static func busyNanoseconds(core: Int) -> UInt64 {
        guard core >= 0, core < cores else { return 0 }
        let w = page + 128 + UInt64(core) * 32
        while true {
            let before = ath_load64(w)
            if before & 1 != 0 { continue }                                // the kernel is writing it
            atomicMemoryFence(ordering: .acquiring)                        // the words are read after the sequence
            let busy = ath_load64(w + 8), since = ath_load64(w + 16), running = ath_load64(w + 24)
            atomicMemoryFence(ordering: .acquiring)                        // and before it is read again
            if ath_load64(w) != before { continue }
            let now = UInt64(max(0, Clock.monotonic()))
            return busy + (running == 1 && now > since ? now - since : 0)
        }
    }

    /// What core `core` was at when the kernel last wrote its words: whether it runs a thread, since when (ns, `Clock.monotonic`'s time), and a number
    /// that changes each time it takes up a thread, the same one again too, or goes idle. The same number at two readings: nothing else ran between them.
    public static func turn(core: Int) -> (number: UInt64, since: UInt64, running: Bool) {
        guard core >= 0, core < cores else { return (0, 0, false) }
        let w = page + 128 + UInt64(core) * 32
        while true {
            let before = ath_load64(w)
            if before & 1 != 0 { continue }
            atomicMemoryFence(ordering: .acquiring)                        // as in `busyNanoseconds`
            let since = ath_load64(w + 16), running = ath_load64(w + 24)
            atomicMemoryFence(ordering: .acquiring)
            if ath_load64(w) == before { return (before, since, running == 1) }
        }
    }

    /// The sum of every core's busy nanoseconds, as of now.
    public static func busyTotal() -> UInt64 {
        var sum: UInt64 = 0
        var c = 0
        while c < cores { sum &+= busyNanoseconds(core: c); c += 1 }
        return sum
    }

    /// The load, in percent (0 to 100), of `busy` nanoseconds of running over `elapsed` nanoseconds on `cores` cores.
    public static func share(busy: UInt64, over elapsed: Int64, cores: Int) -> Int {
        guard elapsed > 0, cores > 0 else { return 0 }
        let whole = UInt64(elapsed) &* UInt64(cores)
        return Int(min(100, (busy &* 100 &+ whole / 2) / whole))
    }

    /// The frames in all and the frames free, as of the kernel's last count.
    public static var frames: (total: UInt64, free: UInt64) { (load64(page + 64), load64(page + 72)) }
}
