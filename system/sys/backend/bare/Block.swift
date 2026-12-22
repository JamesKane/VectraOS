// SPDX-License-Identifier: BSD-3-Clause

// How a program without the floor reads its startup block: `Startup.run`,
// its first act.

/// A handle or a list the floor would keep: without it, `Startup.run`
/// has moved them all into `Startup.current`.
func inheritedTake(_ info: UInt32) -> UInt64 { 0 }
func inheritedInfos() -> [UInt32] { [] }
func inheritedStartup() -> Startup { Startup() }

extension Startup {
    /// A program's first act: reads the block the parent mapped at `address`, sets `Process` from its domain and SchedContext entries.
    public static func run(at address: UInt64) throws(Status) -> Startup {
        guard ld32(address) == 0x5348_5441, ld32(address + 4) == 1 else { throw Status.invalid }
        let total = UInt64(ld32(address + 8))
        let s = Startup()
        let count = UInt64(ld32(address + 12)), table = UInt64(ld32(address + 16))
        guard table + 16 * count <= total else { throw Status.invalid }
        var i: UInt64 = 0
        while i < count {
            s.entries.append(ld32(address + table + 16 * i)); s.raws.append(load64(address + table + 16 * i + 8)); i += 1
        }
        var kept = 0
        while kept < s.entries.count {                                // the epoch and the link map are numbers, not handles
            if s.entries[kept] == HandleType.info(HandleType.epoch) { ownEpoch = s.raws[kept]; s.raws[kept] = 0 }
            if s.entries[kept] == HandleType.info(HandleType.linkMap) { s.raws[kept] = 0 }
            kept += 1
        }
        s.args = try strings(address, total, 20, 24); s.environment = try strings(address, total, 28, 32); s.names = try strings(address, total, 36, 40)
        let directory = Int(ld32(address + 44))
        guard directory <= s.names.count else { throw Status.invalid }
        if directory > 0 { s.directory = s.names[directory - 1] }
        guard let own = s.take(HandleType.domainSelf), let sched = s.take(HandleType.schedContext) else { throw Status.invalid }
        Process.use(own: own.raw, sched: sched.raw)
        _ = own.release(); _ = sched.release()
        read = s
        return s
    }

    /// One of the block's string lists (its count and offset words at `countAt` and `offsetAt`), built in loops (the arm64 short-String rule).
    static func strings(_ address: UInt64, _ total: UInt64, _ countAt: UInt64, _ offsetAt: UInt64) throws(Status) -> [String] {
        var out: [String] = []
        var n = UInt64(ld32(address + countAt)), at = UInt64(ld32(address + offsetAt))
        while n > 0 {
            var bytes: [UInt8] = []
            while true {
                guard at < total else { throw Status.invalid }
                let b = UInt8(truncatingIfNeeded: load8(address + at)); at += 1
                if b == 0 { break }
                bytes.append(b)
            }
            out.append(String(decoding: bytes, as: UTF8.self)); n -= 1
        }
        return out
    }
}

extension Startup {
    /// For a program started with one handle of its own (a service's endpoint, a client's call handle): runs the startup and returns it.
    public static func service(at address: UInt64) throws(Status) -> Handle {
        let s = try run(at: address)
        guard let h = s.take(HandleType.user0) else { throw Status.invalid }
        return h
    }
}
