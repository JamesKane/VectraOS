// [BM] A thread (design 01 §2, 06, 10 §6.1): one frame holding its bookkeeping and its saved registers, whose address is the arena
// slot's data word. The registers are the Crucible's (`frameWords` words at `regs`); the core reaches them only through it.
//
// Words: 0 state, 1 domain record, 2 scheduling-context record, 3 next and 4 prev (the run queue's circular links), 5 last core,
// 6 blockedOn (what it waits on: kind | index | generation), 7 waitSerial, 8 saved (10 §6.1: whether the registers are the thread's
// own to read), 9 slice (ticks left of the slice it was given), 10 the core it runs on, 11 exit code, 16.. registers.

enum ThreadState: UInt64 { case created = 0, ready, running, blocked, exited }

enum Thread {
    static let regs: UInt64 = 16
    private static let wState: UInt64 = 0, wDomain: UInt64 = 1, wSched: UInt64 = 2, wNext: UInt64 = 3, wPrev: UInt64 = 4, wLast: UInt64 = 5
    private static let wBlockedOn: UInt64 = 6, wSerial: UInt64 = 7, wSaved: UInt64 = 8, wSlice: UInt64 = 9, wOn: UInt64 = 10, wExit: UInt64 = 11

    static var maxFrameWords: Int { 512 - Int(regs) }

    /// A thread made but not started: `entry`, `sp` and `arg` are its first registers.
    static func create(domain: UInt64, sched: UInt64, entry: UInt64, sp: UInt64, arg: UInt64, core: Int) -> UInt64? {
        guard Crucible.frameWords <= maxFrameWords, let t = FrameTable.alloc() else { return nil }
        Crucible.writeWord(t + wState * 8, ThreadState.created.rawValue)
        Crucible.writeWord(t + wDomain * 8, domain); Crucible.writeWord(t + wSched * 8, sched)
        Crucible.writeWord(t + wLast * 8, UInt64(core))
        Crucible.initFrame(t + regs * 8, entry: entry, sp: sp, arg: arg)
        return t
    }
    /// Part 2 of the arena's destroy (CoreWorld.scrub): the frame goes back. A thread still queued or running is never freed (slice 8
    /// makes domain_kill take it off first); this refuses by leaking, and says so with a counter in the debug build.
    static func release(_ t: UInt64) {
        let s = state(t)
        if s == .created || s == .exited || s == .blocked { FrameTable.free(t) }
    }

    static func state(_ t: UInt64) -> ThreadState { ThreadState(rawValue: Crucible.readWord(t + wState * 8)) ?? .exited }
    static func setState(_ t: UInt64, _ s: ThreadState) { Crucible.writeWord(t + wState * 8, s.rawValue) }
    static func domain(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wDomain * 8) }
    static func sched(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wSched * 8) }
    static func next(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wNext * 8) }
    static func setNext(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wNext * 8, v) }
    static func prev(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wPrev * 8) }
    static func setPrev(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wPrev * 8, v) }
    static func lastCore(_ t: UInt64) -> Int { Int(Crucible.readWord(t + wLast * 8)) }
    static func setLastCore(_ t: UInt64, _ c: Int) { Crucible.writeWord(t + wLast * 8, UInt64(c)) }
    static func slice(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wSlice * 8) }
    static func setSlice(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wSlice * 8, v) }
    static func blockedOn(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wBlockedOn * 8) }
    static func setBlockedOn(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wBlockedOn * 8, v) }
    static func exitCode(_ t: UInt64) -> UInt64 { Crucible.readWord(t + wExit * 8) }
    static func setExit(_ t: UInt64, _ v: UInt64) { Crucible.writeWord(t + wExit * 8, v) }
    static func registers(_ t: UInt64) -> UInt64 { t + regs * 8 }
}
