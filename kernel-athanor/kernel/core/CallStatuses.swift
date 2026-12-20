// [BM] Which statuses each call has returned since boot (debug build only): a word per call and status, set to 1 the first time that call returns
// that status. A plain store of the same value from any core is idempotent, so nothing here is atomic or locked. The trap notes a call's status
// as it returns at once, or as the thread it blocked comes back to run (`Kernel.switchTo` reads the status register its waker set). The harness
// lists the table at the end of the boot, and the boot check compares it with kernel/tests/call-statuses.txt: a status not listed there fails.
// Four frames: 64 call numbers (the ABI's ceiling) times 32 statuses; a status of 31 or more is counted as 31 ("another value").

enum CallStatuses {
    static let calls: UInt64 = 64, statuses: UInt64 = 32
    static let frames: UInt64 = calls * statuses * 8 / 4096
    /// The table's base (Kernel.arenaTable word 40), 0 before boot and in a release kernel.
    static var base: UInt64 { unsafe Kernel.arenaTable == 0 ? 0 : Crucible.readWord(unsafe Kernel.arenaTable + 40 * 8) }

    static func boot() -> Bool {
#if ATHANOR_RELEASE
        return true
#else
        guard let f = FrameTable.allocRun(frames) else { return false }
        var i: UInt64 = 0
        while i < frames { Crucible.zeroPage(f + i * 4096); i += 1 }
        Crucible.writeWord(unsafe Kernel.arenaTable + 40 * 8, f)
        return true
#endif
    }

    static func shutdown() {
        let b = base
        guard b != 0 else { return }
        Crucible.writeWord(unsafe Kernel.arenaTable + 40 * 8, 0)
        var i: UInt64 = 0
        while i < frames { FrameTable.free(b + i * 4096); i += 1 }
    }

    @inline(__always) static func note(_ number: UInt64, _ status: UInt64) {
#if !ATHANOR_RELEASE
        let b = base
        guard b != 0, number != 0, number < calls else { return }                 // 0 and numbers past the ceiling are no call
        let s = status < statuses ? status : statuses - 1
        Crucible.writeWord(b + (number * statuses + s) * 8, 1)
#endif
    }

    /// The statuses `number` has returned, as bits (bit n: status n; bit 31: a value of 31 or more).
    static func seen(_ number: UInt64) -> UInt64 {
        let b = base
        guard b != 0, number < calls else { return 0 }
        var bits: UInt64 = 0, s: UInt64 = 0
        while s < statuses { if Crucible.readWord(b + (number * statuses + s) * 8) != 0 { bits |= 1 << s }; s += 1 }
        return bits
    }
}
