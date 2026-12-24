// [BM] Says what the handoff's memory words held (the core reads and checks them: core/Handoff.swift). Written for this
// tree: the kernel's frames are still its fixed layout; the range table is what the memory manager takes over from it,
// and bootfs is what userboot will read. Boot core, once. Does nothing without a handoff.
import KernelC

func reportHandoffMemory() {
    guard let h = HandoffSummary.read() else { return }   // reads before the console's lock: bootfs may be large
    console {
        putsRaw("athanor: free RAM "); putDecRaw(h.freeBytes >> 20); putsRaw(" MiB in "); putDecRaw(h.freeRanges)
        putsRaw(" ranges ("); putDecRaw(h.tableCount); putsRaw(" in the table), kernel layout "); putsRaw(h.layoutAgrees ? "ok" : "MISMATCH")
        putsRaw("\n")
        if h.hasBootfs {
            putsRaw("athanor: bootfs "); putDecRaw(h.bootfsSize); putsRaw(" bytes at "); putHexRaw(h.bootfs)
            putsRaw(h.bootfsRanged ? " (in the table)" : " (NOT in the table)")
            putsRaw(", head "); putHexRaw(h.bootfsHead); putsRaw(", sum of its words "); putHexRaw(h.bootfsSum)
            putsRaw("\n")
        } else {
            putsRaw("athanor: no bootfs\n")
        }
        putsRaw("athanor: ACPI RSDP at "); putHexRaw(h.rsdp); putsRaw("\n")
        if Handoff.word(40) != 0 { putsRaw("athanor: power off: PM1a control port "); putHexRaw(Handoff.word(40)); putsRaw(", value "); putHexRaw(Handoff.word(41)); putsRaw("\n") }
        if Handoff.word(44) != 0 { putsRaw("athanor: warm boot "); putDecRaw(Handoff.word(44)); putsRaw("\n") }
        if h.cmdline != 0 {
            putsRaw("athanor: cmdline "); putDecRaw(h.cmdlineLength); putsRaw(" bytes: \"")
            var i: UInt64 = 0
            while i < h.cmdlineLength { putc(HandoffSummary.byte(h.cmdline + i)); i += 1 }
            putsRaw("\"\n")
        } else {
            putsRaw("athanor: no cmdline\n")
        }
    }
}

/// Builds the core's frame table from the handoff (mapping the RAM it names) and exercises it: 256 frames taken and
/// dirtied, given back, taken again and found zeroed (K.43), given back. The frames are chained through their own first
/// word, so nothing else holds them. Boot core, once. Does nothing without a handoff.
func bootFrameTable() {
    guard hasLoader() else { return }
    guard let t = FrameTable.boot() else {
        console { putsRaw("athanor: frame table: NONE (no mapped free range could hold it)\n") }
        return
    }
#if !ATHANOR_RELEASE
    let (ok, zeroed, taken) = frameTableExercise(free: t.free)
#endif
    console {
        putsRaw("athanor: frame table: "); putDecRaw(t.frames); putsRaw(" frames, "); putDecRaw(t.free); putsRaw(" free, ")
        putDecRaw(FrameTable.reservedFrames); putsRaw(" reserved, table "); putDecRaw(t.tableBytes); putsRaw(" bytes at ")
        putHexRaw(t.tableAddress)
#if ATHANOR_RELEASE
        putsRaw("\n")
#else
        putsRaw(ok ? ", 256 frames taken, dirtied, freed, taken zeroed and freed, balanced\n" : ", EXERCISE FAILED"); if !ok { putsRaw(" (zeroed "); putDecRaw(zeroed ? 1 : 0); putsRaw(", taken "); putDecRaw(taken); putsRaw(", balanced "); putDecRaw(FrameTable.balanced ? 1 : 0); putsRaw(", free "); putDecRaw(FrameTable.freeFrames); putsRaw(")\n") }
#endif
        putsRaw("athanor: contiguous pool: "); putDecRaw(ContiguousPool.frames); putsRaw(" frames at "); putHexRaw(ContiguousPool.base)
        putsRaw(", "); putDecRaw(ContiguousPool.frames >> 8); putsRaw(" MiB")
        let share = ContiguousPool.frames(forFree: t.frames)
        if ContiguousPool.frames < share { putsRaw(" of the "); putDecRaw(share >> 8); putsRaw(" wanted: no aligned run of that is free") }
        putsRaw("\n")
    }
    var i: UInt64 = 0, missing: UInt64 = 0
    while i < Handoff.rangeCount {
        let pages = FrameTable.leftOut(i), r = Handoff.range(i)
        i += 1
        guard pages > 0 else { continue }
        missing += pages
        console {
            putsRaw("athanor: RAM LEFT OUT: "); putDecRaw(pages); putsRaw(" of the "); putDecRaw(r.size / FrameTable.pageBytes)
            putsRaw(" pages at "); putHexRaw(r.base); putsRaw("\n")
        }
    }
    if missing == 0 { console { putsRaw("athanor: frame table: holds every free range of the handoff\n") } }
    SupportPage.install()                       // after the exercise, before any test counts frames
}

#if !ATHANOR_RELEASE
/// The debug build's start-up exercise of the table: 256 frames taken, dirtied and freed, then taken again (they must come back zeroed) and freed,
/// and the counts balanced. Whether it held, whether the frames came back zeroed, and how many the last round took.
func frameTableExercise(free: UInt64) -> (ok: Bool, zeroed: Bool, taken: UInt64) {
    var zeroed = true, taken: UInt64 = 0
    var round = 0
    while round < 2 {
        var last: UInt64 = 0
        taken = 0
        while taken < 256, let pa = FrameTable.alloc() {
            var w: UInt64 = 0
            while w < 512 { if Crucible.readWord(pa + w * 8) != 0 { zeroed = false }; w += 1 }   // the second round finds zeros
            Crucible.writeWord(pa, last); Crucible.writeWord(pa + 4088, ~0)                     // dirty it; chain the last one
            last = pa; taken += 1
        }
        while last != 0 { let before = Crucible.readWord(last); if !FrameTable.free(last) { zeroed = false }; last = before }
        round += 1
    }
    return (zeroed && taken == 256 && FrameTable.balanced && FrameTable.freeFrames == free, zeroed, taken)
}
#endif

/// `athanor.panic=fatal` or `athanor.panic=fault` on the command line: the kernel panics at the end of its own start, to show what a panic says and does
/// (a message and a halt, or the machine off for `fatal`); on arm64 `athanor.panic=stack` faults with no stack to report on. A boot without the
/// word does nothing here.
func panicTest() {
    guard !previousPanicked, let h = HandoffSummary.read(), h.cmdline != 0 else { return }       // a panic's record means the test has been run
    let want: StaticString = "athanor.panic="
    let n = UInt64(want.utf8CodeUnitCount)
    var at: UInt64 = 0
    while at + n + 3 < h.cmdlineLength {
        var k: UInt64 = 0
        while k < n, unsafe HandoffSummary.byte(h.cmdline + at + k) == want.utf8Start[Int(k)] { k += 1 }
        if k == n {
            if HandoffSummary.byte(h.cmdline + at + n) == UInt8(ascii: "m") { return }           // `masked`: panicBesideLock's
            if HandoffSummary.byte(h.cmdline + at + n + 1) == UInt8(ascii: "a"), HandoffSummary.byte(h.cmdline + at + n + 2) == UInt8(ascii: "t") {
                console { putsRaw("athanor: PANIC: panic test: fatal\n") }
                PanicRecord.end()
                _ = Crucible.firmware(2, 0, 0)
                arch_halt()
            }
#if arch(arm64)
            if HandoffSummary.byte(h.cmdline + at + n) == UInt8(ascii: "s") { arch_panic_without_stack() }
#endif
            Crucible.writeWord(0x7000_0000_0000, 1)    // a store far outside everything the kernel maps
        }
        at += 1
    }
}

#if !ATHANOR_RELEASE
/// `athanor.panic=masked`: 0, then 1 (a core is asked to take the console's lock) and 2 (it has it, and keeps it).
nonisolated(unsafe) var lockHolder: UInt64 = 0
private func lockHolderWord() -> UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(&lockHolder) }

/// With `athanor.panic=masked` on the command line: once another core holds the console's lock, with its interrupts masked as they are wherever the
/// kernel runs, and never lets go, this one panics with an exception. The panic takes no lock and waits for no core, so it is told, recorded and
/// the machine reset as any other. Called once the other cores are up.
func panicBesideLock() {
    guard !previousPanicked, commandLineHas("athanor.panic=masked") else { return }
    guard coresOnline > 1 else { console { putsRaw("athanor: panic test: masked needs another core\n") }; return }
    unsafe NativeWorld.store(lockHolderWord(), 1, .release)
    Crucible.kick(1)
    while unsafe NativeWorld.load(lockHolderWord(), .acquire) != 2 { Crucible.relax() }
    Crucible.writeWord(0x7000_0000_0000, 1)                                                     // as panicTest's `fault`
}

/// Another core, between runs: takes the lock when asked, and ends here.
func holdLockIfAsked() {
    guard unsafe NativeWorld.load(lockHolderWord(), .acquire) == 1 else { return }
    console {
        guard unsafe NativeWorld.exchange(lockHolderWord(), 2, .acqRel) == 1 else { return }     // another core was first
        while true { Crucible.relax() }
    }
}
#endif

/// Keys the random generator (core/Random.swift, call 37) from what the machine has, once, and says which sources it used.
func seedRandom() {
    Random.seed()
    console { putsRaw("athanor: random: seeded from "); Random.describe { putsRaw($0) }; putsRaw("\n") }
}
