// The machine's load, read from the support page the kernel keeps (no call): how long each core has run a thread, and the frames in all and free.
// A reading of one core gives the nanoseconds it has run threads up to now; the load over an interval is the difference of two readings over the
// time between them. Memory is counted by the kernel about every quarter second.

public enum Load {
    private static let page = supportPage

    /// The cores the kernel reports (the support page's).
    public static var cores: Int { Int(min(load64(page + 8), 16)) }

    /// Nanoseconds core `core` has spent running threads, as of now (counter time). Zero for a core the kernel does not report.
    public static func busyNanoseconds(core: Int) -> UInt64 {
        guard core >= 0, core < cores else { return 0 }
        let w = page + 128 + UInt64(core) * 32
        while true {
            let before = load64(w)
            if before & 1 != 0 { continue }                                // the kernel is writing it
            let busy = load64(w + 8), since = load64(w + 16), running = load64(w + 24)
            if load64(w) != before { continue }
            let now = UInt64(max(0, Clock.monotonic()))
            return busy + (running == 1 && now > since ? now - since : 0)
        }
    }

    /// The frames in all and the frames free, as of the kernel's last count.
    public static var frames: (total: UInt64, free: UInt64) { (load64(page + 64), load64(page + 72)) }
}
