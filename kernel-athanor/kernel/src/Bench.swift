// [BM] Measurements that settle open questions of design/09 (Q13, Q15, Q16). Each is a loop of
// N operations timed with the counter, repeated in batches; the median of the batches is reported
// with the min and max, never one call (the counter ticks every 41.7 ns at 24 MHz).
// Host leg: QEMU hvf on the host's own cores (not a board). Memory is the user block's RAM, 0x4800_0000 on (kernel-only).
import KernelC
import Synchronization

let benchBase: UInt64 = ramBase + 0x0800_0000
let reps = 9

let phaseAddress: UInt64 = benchBase + 0x840      // the phase to run (0xff: stop)
let doneAddress: UInt64 = benchBase + 0x880       // cores finished with the phase
let participantsAddress: UInt64 = benchBase + 0x800

func ptr(_ address: UInt64) -> UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))! }

/// Times `reps` batches of `n` calls of `body`; returns (median, min, max) in ns x 10 per call.
@inline(never)
func timed(_ n: UInt64, _ body: (UInt64) -> Void) -> (UInt64, UInt64, UInt64) {
    let freq = arch_cntfrq()
    var t: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0, 0)
    withUnsafeMutableBytes(of: &t) { raw in
        let a = unsafe raw.baseAddress!.assumingMemoryBound(to: UInt64.self)
        var r = 0
        while r < reps {
            let t0 = arch_cntvct()
            var i: UInt64 = 0
            while i < n { body(i); i += 1 }
            unsafe a[r] = tenthsNs(arch_cntvct() &- t0, calls: n, freq: freq)
            r += 1
        }
    }
    return withUnsafeMutableBytes(of: &t) { raw in
        let a = unsafe raw.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let s = unsafe summarise(a, reps)
        return (s.median, s.min, s.max)
    }
}

func putTenths(_ x: UInt64) { putDecRaw(x / 10); putc(46); putDecRaw(x % 10) }

func putStats(_ s: (UInt64, UInt64, UInt64)) {
    putsRaw("median "); putTenths(s.0); putsRaw(" ns  min "); putTenths(s.1); putsRaw("  max "); putTenths(s.2)
}

// MARK: phases (run by every participating core)

/// 1: fetchMax that always wins (a claim), each core on its own word.   2: the same, one shared word.
/// 3: fetchAdd, each core on its own word.   4: fetchAdd, one shared word.
func runPhase(_ phase: UInt64, _ core: UInt64) -> (UInt64, UInt64, UInt64) {
    let own = unsafe ptr(benchBase + 0x1000 + core * 128)
    let shared = unsafe ptr(benchBase)
    switch phase {
    case 1: return timed(200_000) { i in _ = unsafe NativeWorld.fetchMax(own, i + 1, .acqRel) }
    case 2: return timed(200_000) { i in _ = unsafe NativeWorld.fetchMax(shared, i + 1, .acqRel) }
    case 3: return timed(200_000) { _ in _ = unsafe NativeWorld.fetchAdd(own, 1, .acqRel) }
    case 5, 6: return pingPong(core)         // 5: wake by wfe/sev, 6: by GIC SGI (the run sets `wakeAddress` first)
    default: return timed(200_000) { _ in _ = unsafe NativeWorld.fetchAdd(shared, 1, .acqRel) }
    }
}

// MARK: milestone 7: what one wake costs, with nothing else in the way

/// Core 0 and core 1 hand a counter back and forth, each side sleeping (`wfe` or `wfi`, as `wakeAddress` says) until the other kicks it:
/// a round trip is TWO wakes plus two stores and two loads. No scheduler, no domain, no lock.
let pingAddress = benchBase + 0x2000, pongAddress = benchBase + 0x2080
func pingPong(_ core: UInt64) -> (UInt64, UInt64, UInt64) {
    let ping = unsafe ptr(pingAddress), pong = unsafe ptr(pongAddress)
    if core == 0 {
        return timed(20_000) { _ in
            let v = unsafe NativeWorld.load(ping, .relaxed) &+ 1
            unsafe NativeWorld.store(ping, v, .release)
            kick(1)
            while unsafe NativeWorld.load(pong, .acquire) != v { idleWait() }
        }
    }
    return timed(20_000) { _ in
        let mine = unsafe NativeWorld.load(pong, .relaxed)
        var v = unsafe NativeWorld.load(ping, .acquire)
        while v == mine { idleWait(); v = unsafe NativeWorld.load(ping, .acquire) }
        unsafe NativeWorld.store(pong, v, .release)
        kick(0)
    }
}

func secondaryLoop(_ core: UInt64) -> Never {
    var seen: UInt64 = 0
    while true {
        warmCheck()
#if !ATHANOR_RELEASE
        holdLockIfAsked()
#endif
        if unsafe NativeWorld.load(ptr(mcGoAddress), .acquire) == 1, unsafe core < NativeWorld.load(ptr(mcCoresAddress), .acquire) {    // a core past the count goes on taking interrupts below
            athanorCoreLoop(core)
            while unsafe NativeWorld.load(ptr(mcGoAddress), .acquire) == 1, unsafe NativeWorld.load(ptr(mcDoneAddress), .acquire) == 1 { arch_wfe(); warmCheck() }   // until the run ends, or the next begins (it clears mcDone first)
        }
        if unsafe NativeWorld.load(interruptsEverywhere(), .acquire) == 1 { arch_wfi(); warmCheck(); drainInterrupts(); continue }
        let word = unsafe NativeWorld.load(ptr(phaseAddress), .acquire)
        if word == seen { arch_wfe(); warmCheck(); continue }
        seen = word
        let p = word & 0xff                      // the phase; the rest is a sequence number
        if p == 0xff { enterIdle(core) }
        let participants = unsafe NativeWorld.load(ptr(participantsAddress), .acquire)
        if core < participants {
            let s = runPhase(p, core)
            console { putsRaw("  core "); putDecRaw(core); putsRaw(": "); putStats(s); putsRaw("\n") }
        }
        _ = unsafe NativeWorld.fetchAdd(ptr(doneAddress), 1, .acqRel)
        arch_sev()
    }
}

/// Boot core: run `phase` on `cores` cores together; returns when all have printed.
nonisolated(unsafe) var sequence: UInt64 = 0
func runTogether(_ phase: UInt64, cores: UInt64, started: UInt64, label: StaticString) {
    console { putsRaw(label); putsRaw(" ("); putDecRaw(cores); putsRaw(" cores)\n") }
    unsafe NativeWorld.store(ptr(participantsAddress), cores, .release)
    unsafe NativeWorld.store(ptr(doneAddress), 0, .release)
    sequence += 1
    unsafe NativeWorld.store(ptr(phaseAddress), sequence << 8 | phase, .release)
    arch_sev()
    let s = runPhase(phase, 0)
    console { putsRaw("  core 0: "); putStats(s); putsRaw("\n") }
    while unsafe NativeWorld.load(ptr(doneAddress), .acquire) < started - 1 { arch_wfe() }
}

// MARK: Q13: the fastest create/destroy cycle of one slot, with the real code

@inline(never)
func slotCycles() {
    let slot = unsafe ptr(benchBase + 0x4000)
    let s = timed(100_000) { _ in
        unsafe CountedSlot<NativeWorld, SoundPins>.kill(slot)
        _ = unsafe CountedSlot<NativeWorld, SoundPins>.create(slot, data: 7)
    }
    console {
        putsRaw("Q13 kill+create cycle of one slot, one core: "); putStats(s); putsRaw("\n")
        let cycleTenths = s.0
        // 2^31 generations at that rate, in seconds
        let seconds = (UInt64(1) << 31) * cycleTenths / 10_000_000_000
        putsRaw("Q13   2^31 cycles at the median: "); putDecRaw(seconds); putsRaw(" s\n")
    }
}

// MARK: Q15: the layout the ring and objects rely on

func layoutChecks() {
    console {
        putsRaw("Q15 Atomic<UInt64>: size "); putDecRaw(UInt64(MemoryLayout<Atomic<UInt64>>.size))
        putsRaw(" align "); putDecRaw(UInt64(MemoryLayout<Atomic<UInt64>>.alignment))
        putsRaw(" (rebinding a UInt64 word to it needs 8 and 8)\n")
    }
}

func runBenchmarks(started: UInt64) {
    layoutChecks()
    slotCycles()
    runTogether(1, cores: 1, started: started, label: "Q16 fetchMax (a winning claim), own word")
    if started >= 2 {
        runTogether(1, cores: started, started: started, label: "Q16 fetchMax, own word each")
        runTogether(2, cores: started, started: started, label: "Q16 fetchMax, ONE shared word")
        runTogether(4, cores: started, started: started, label: "     fetchAdd, ONE shared word")
        wr(wakeAddress, 0)
        runTogether(5, cores: 2, started: started, label: "M7 wake round trip, core 0 <-> core 1, nothing else: wfe/sev (two wakes)")
        if rd(gicReadyAddress) == started {
            wr(wakeAddress, 1)
            runTogether(6, cores: 2, started: started, label: "M7 wake round trip, core 0 <-> core 1, nothing else: GIC SGI + wfi (two wakes)")
            wr(wakeAddress, 0)
        }
    }
    unsafe NativeWorld.store(ptr(phaseAddress), 0xff, .release)
    arch_sev()
}
