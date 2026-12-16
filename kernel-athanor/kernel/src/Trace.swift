// [BM] Milestone 8: where the cross-core call's time goes. Timestamps at fixed points of the call path, on both cores, into PRIVATE per-core
// logs (so the instrumentation shares no cache line between cores: it only adds a few stores a stamp), paired by time after the run.
// Slots (the same meaning on the calling and the replying core):
//   0 the svc entry (the exception-entry stamp)   1 kernel lock held   2 just before the kick   3 just after it
//   4 end of the call (the incoming frame loaded)   5 an idle core noticed work   6 its switch is done (about to `eret`)
//   7 idle: lock taken and the thread dequeued   8 idle: the outgoing (idle) frame saved; 8 -> 6 is the incoming frame load and the unlock
import KernelC

let traceOnAddress: UInt64 = kdata + 0xD078
let traceBase: UInt64 = benchBase + 0x10_0000
let traceEntries: UInt64 = 2048
let traceWarmup: UInt64 = 256

func traceCoreBase(_ c: UInt64) -> UInt64 { traceBase + c * 0x5_0000 }
func traceData(_ c: UInt64, _ slot: UInt64) -> UInt64 { traceCoreBase(c) + 0x1000 + slot * 0x4000 }

@inline(__always) func trace(_ slot: UInt64, _ t: UInt64) {
    if rd(traceOnAddress) == 0 { return }
    let c = arch_core_index()
    if c > 1 { return }
    let base = traceCoreBase(c)
    let n = rd(base + slot * 8)
    if n < traceEntries { wr(traceData(c, slot) + n * 8, t); wr(base + slot * 8, n + 1) }
}

func traceStart() {
    var c: UInt64 = 0
    while c < 2 { var s: UInt64 = 0; while s < 16 { wr(traceCoreBase(c) + s * 8, 0); s += 1 }; c += 1 }
    wr(traceOnAddress, 1)
}

/// ns x 10 median/min/max of (first `toSlot` event on `toCore` at or after each `fromSlot` event on `fromCore`) - (that event), warm-up skipped.
func pairStats(_ fc: UInt64, _ fs: UInt64, _ tc: UInt64, _ ts: UInt64, after: Bool = false) -> (UInt64, UInt64, UInt64, UInt64) {
    let nf = rd(traceCoreBase(fc) + fs * 8), nt = rd(traceCoreBase(tc) + ts * 8)
    let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(traceBase + 0x20_0000))!
    var j: UInt64 = 0, k = 0
    var i = traceWarmup
    while i < nf {
        let t0 = rd(traceData(fc, fs) + i * 8)
        while j < nt && (after ? rd(traceData(tc, ts) + j * 8) <= t0 : rd(traceData(tc, ts) + j * 8) < t0) { j += 1 }
        if j >= nt { break }
        let d = rd(traceData(tc, ts) + j * 8) &- t0
        if d < 1_000_000 { unsafe out[k] = d; k += 1 }
        i += 1
    }
    if k == 0 { return (0, 0, 0, 0) }
    let s = unsafe summarise(out, k)
    let f = arch_cntfrq()
    return (tenthsNs(s.median, calls: 1, freq: f), tenthsNs(s.min, calls: 1, freq: f), tenthsNs(s.max, calls: 1, freq: f), UInt64(k))
}

func traceLine(_ name: StaticString, _ r: (UInt64, UInt64, UInt64, UInt64)) {
    putsRaw("  "); putsRaw(name)
    var pad = 54 - name.utf8CodeUnitCount; while pad > 0 { putc(32); pad -= 1 }
    putTenths(r.0); putsRaw(" ns  (min "); putTenths(r.1); putsRaw(", max "); putTenths(r.2); putsRaw(", n "); putDecRaw(r.3); putsRaw(")\n")
}

func reportTrace(_ label: StaticString, awake: UInt64 = 0) {
    wr(traceOnAddress, 0)
    console {
        putsRaw("M8 cross-core call (client core 0, server core 1), where the time goes, "); putsRaw(label); if awake != 0 { putsRaw(" "); putDecRaw(awake) }; putsRaw("; medians of paired stamps:\n")
        traceLine("ROUND TRIP: svc entry -> next svc entry", pairStats(0, 0, 0, 0, after: true))
        putsRaw(" on the critical path, in order:\n")
        traceLine("client: kernel lock", pairStats(0, 0, 0, 1))
        traceLine("client: lookup, pin, frame stores", pairStats(0, 1, 0, 2))
        traceLine("KICK -> server noticed work", pairStats(0, 2, 1, 5))
        traceLine("server: noticed -> locks taken, dequeued", pairStats(1, 5, 1, 7))
        traceLine("server: read the idle frame's 5 lines (diagnostic)", pairStats(1, 7, 1, 9))
        traceLine("server: then write the idle thread's frame", pairStats(1, 9, 1, 8))
        traceLine("server: load the server's frame, unlock", pairStats(1, 8, 1, 6))
        traceLine("server: eret -> its reply svc entry (EL0)", pairStats(1, 6, 1, 0))
        traceLine("server: kernel lock", pairStats(1, 0, 1, 1))
        traceLine("server: lookup, pin, reply frame stores", pairStats(1, 1, 1, 2))
        traceLine("REPLY KICK -> client noticed work", pairStats(1, 2, 0, 5))
        traceLine("client: noticed -> locks taken, dequeued", pairStats(0, 5, 0, 7))
        traceLine("client: read the idle frame's 5 lines (diagnostic)", pairStats(0, 7, 0, 9))
        traceLine("client: then write the idle thread's frame", pairStats(0, 9, 0, 8))
        traceLine("client: load the client's frame, unlock", pairStats(0, 8, 0, 6))
        traceLine("client: eret -> its next svc entry (EL0)", pairStats(0, 6, 0, 0))
        putsRaw(" off the critical path (overlapped by the other core):\n")
        traceLine("client: enqueue + kick", pairStats(0, 2, 0, 3))
        traceLine("client: pick, save, unpin, unlock, load idle", pairStats(0, 3, 0, 4))
        traceLine("server: enqueue + kick", pairStats(1, 2, 1, 3))
        traceLine("server: pick, save, unpin, unlock, load idle", pairStats(1, 3, 1, 4))
    }
}
