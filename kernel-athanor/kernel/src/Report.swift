// [BM] What a client reports when it finishes a run, and the summaries (S3 round trips, S4 load).
import KernelC

let callsPerBatch: UInt64 = 50_000

/// ns x 10 per round trip: (median, min, max) over the batches of phase `a` and, if `b >= 0`, `b`.
func phaseStats(_ buffer: UInt64, _ a: Int, _ b: Int) -> (UInt64, UInt64, UInt64) {
    let out = unsafe w(scratch)
    var n = 0
    var which = 0
    while which < 2 {
        let phase = which == 0 ? a : b; which += 1
        if phase < 0 { continue }
        var i = 0
        while i < 21 { unsafe out[n] = unsafe w(buffer)[phase * 32 + i]; n += 1; i += 1 }
    }
    let s = unsafe summarise(out, n)
    let freq = arch_cntfrq()
    func ns10(_ t: UInt64) -> UInt64 { tenthsNs(t, calls: callsPerBatch, freq: freq) }
    return (ns10(s.median), ns10(s.min), ns10(s.max))
}

func reportS3(_ buffer: UInt64, cross: Bool, ipi: UInt64) {
    let q = phaseStats(buffer, 0, 2), h = phaseStats(buffer, 1, 3), c = phaseStats(buffer, 4, -1)
    let q0 = phaseStats(buffer, 0, -1), h0 = phaseStats(buffer, 1, -1), q1 = phaseStats(buffer, 2, -1), h1 = phaseStats(buffer, 3, -1)
    console {
        if cross {
            putsRaw("S3 host leg, CROSS core (client core 0, server core 1; kick = ")
            putsRaw(ipi == 1 ? "a GIC SGI, wake by wfi" : (ipi >= 2 ? "wfe/sev, the other cores asleep in wfi" : "wfe/sev, NOT an IPI")); putsRaw("), call+reply round trip:\n")
            putsRaw("  every call is queued and kicked (handoff cannot cross cores): "); putStats(q); putsRaw("   [A "); putTenths(q0.0); putsRaw(", A' "); putTenths(q1.0); putsRaw("]\n")
            putsRaw("  (the handoff phases run the same path across cores): "); putStats(h); putsRaw("\n")
            putsRaw("  control (server spins 1 us): "); putStats(c); putsRaw("  delta over handoff phase "); putTenths(c.0 &- h.0); putsRaw(" ns\n")
            putsRaw("  target <= 1.5 us: "); putsRaw(q.0 <= 15_000 ? "met on this host\n" : "NOT met on this host\n")
            reportChecks(buffer)
            return
        }
        putsRaw("S3 host leg, one core, call+reply round trip (domain switch both ways, pin, lock):\n")
        putsRaw("  queue   (no handoff): "); putStats(q); putsRaw("   [A "); putTenths(q0.0); putsRaw(", A' "); putTenths(q1.0); putsRaw("]\n")
        putsRaw("  handoff             : "); putStats(h); putsRaw("   [B "); putTenths(h0.0); putsRaw(", B' "); putTenths(h1.0); putsRaw("]\n")
        putsRaw("  control (server spins 1 us): "); putStats(c); putsRaw("  delta over handoff "); putTenths(c.0 &- h.0); putsRaw(" ns\n")
        // the rule fixed in spikes/s3-s4/PLAN.md: median >= 10 % lower AND the ranges do not overlap
        let lower = h.0 * 10 <= q.0 * 9
        let disjoint = h.2 < q.1
        putsRaw("  handoff clearly wins (median >= 10% lower: "); putsRaw(lower ? "yes" : "no")
        putsRaw("; ranges disjoint: "); putsRaw(disjoint ? "yes" : "no"); putsRaw("): ")
        putsRaw(lower && disjoint ? "YES\n" : "NO\n")
        putsRaw("  target <= 1.5 us: "); putsRaw(h.0 <= 15_000 && q.0 <= 15_000 ? "met on this host\n" : "NOT met\n")
        reportChecks(buffer)
    }
}

/// What a run says about its call path (which lock, where the frame load is) and, when the client checks replies, the mismatches.
func reportChecks(_ buffer: UInt64) {
    putsRaw("  call path: "); putsRaw(rd(lockKindAddress) == 2 ? "SPLIT (endpoint lock + core queue locks)" : "one kernel lock"); putsRaw(rd(shortAddress) != 0 ? ", frame load outside the lock\n" : ", whole switch locked\n")
    if rd(shortFrameAddress) != 0 || rd(chkAddress) != 0 {
        putsRaw("  reply check ("); putsRaw(rd(shortFrameAddress) == 3 ? "CONTROL: x2 corrupted on purpose" : (rd(shortFrameAddress) == 2 ? "registers it did not load poisoned" : (rd(shortFrameAddress) == 0 ? "full frame" : "short frame"))); putsRaw("): reply mismatches ")
        putDecRaw(unsafe w(buffer)[160]); putsRaw(unsafe w(buffer)[160] == 0 ? " (ok)\n" : " (BAD: the number is void)\n")
    }
}

nonisolated(unsafe) var baseAggregate: UInt64 = 0         // calls/s of the one-core, no-hold load run

func tenthsPercent(_ part: UInt64, _ whole: UInt64) { putTenths(whole == 0 ? 0 : part * 1000 / whole) }

func summariseLoad(_ r: Run) {
    var calls: UInt64 = 0, wait: UInt64 = 0, kernel: UInt64 = 0, allocWait: UInt64 = 0
    var c: UInt64 = 0
    var corrupt = false
    while c < r.cores { if rd(cb(c) + cCalls) == ~0 { corrupt = true }; calls += rd(cb(c) + cCalls) == ~0 ? 0 : rd(cb(c) + cCalls); wait += rd(cb(c) + cWaitTotal); allocWait += rd(cb(c) + cAllocWaitTotal); kernel += rd(cb(c) + cKernelTotal); c += 1 }
    let window = rd(deadlineAddress) - rd(startAddress)
    let freq = arch_cntfrq()
    let aggregate = calls * freq / window                              // calls per second, all cores
    let baseSlot = kdata + 0xD200 + (r.kind == 3 ? 8 + (r.ticket == 2 ? 3 : 0) + (r.calls == 0 ? 0 : (r.calls == 1 ? 1 : 2)) : 0) * 8
    if r.cores == 1 && r.hold == 0 { wr(baseSlot, aggregate) }
    let base = rd(baseSlot)
    let efficiency = base == 0 ? 0 : aggregate * 1000 / (r.cores * base)
    console {
        if r.kind == 3 {
            putsRaw("S4 memory ("); putsRaw(r.calls == 0 ? "fault-only" : (r.calls == 1 ? "mixed, 1 call per fault" : "mixed, 4 calls per fault")); putsRaw("), ")
            putsRaw(r.ticket == 2 ? "SPLIT locks (object, magazines), " : "one kernel lock, ")
        } else {
            putsRaw("S4 call-heavy, "); putsRaw(r.ticket == 2 ? "SPLIT: lock per endpoint + per core, frame load outside, " : r.ticket == 0 ? "test-and-set lock" : "ticket lock")
            if r.ticket != 2 { putsRaw(r.short == 0 ? ", whole switch locked, " : ", frame load outside the lock, ") }
        }
        putDecRaw(r.cores); putsRaw(" cores, "); putsRaw(r.hold == 0 ? "no injected hold" : "hold 5 ticks (~210 ns) inside the lock"); if r.noZero != 0 { putsRaw(" [CONTROL: zeroing skipped]") }
        putsRaw(": "); putDecRaw(aggregate / 1000); putsRaw(r.kind == 3 ? " kfaults/s total, " : " kcalls/s total, "); putDecRaw(aggregate / r.cores / 1000)
        putsRaw(" per core, scaling "); putTenths(efficiency); putsRaw("% of linear; lock wait ")
        tenthsPercent(wait, kernel); putsRaw("% of kernel time"); if r.kind == 3 { putsRaw(" (allocator lock "); tenthsPercent(allocWait, kernel); putsRaw("%)") }
        putsRaw(corrupt ? "  ZERO-FILL VIOLATED\n" : "\n")
    }
}

/// Syscall 6 (under the lock): a client is done. Record, summarise when all are, start the next run.
func finishClient(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    let r = run(rd(configAddress))
    if r.kind < 2 {
        reportS3(unsafe f[0], cross: r.kind == 1, ipi: r.ipi)
        if r.trace == 1 { reportTrace(r.ipi >= 3 ? "wfe/sev, cores 0..N-1 in wfe, rest in wfi, N =" : r.lean == 1 ? (r.ipi == 1 ? "LEAN, SGI + wfi" : (r.ipi == 2 ? "LEAN, wfe/sev, others in wfi" : "LEAN, wfe/sev, all cores in wfe")) : r.ipi == 1 ? "SGI + wfi" : (r.ipi == 2 ? "wfe/sev, others in wfi" : "wfe/sev, all cores in wfe"), awake: r.ipi >= 3 ? r.ipi : 0) }
        launch(rd(configAddress) + 1)
        unsafe switchTo(me, idleThread(me), f)
        return
    }
    if r.kind == 4 {
        s5Report(r); wr(s5Active, 0)
        launch(rd(configAddress) + 1)
        unsafe switchTo(me, idleThread(me), f)
        return
    }
    let data = unsafe f[0]
    wr(cb(me) + cCalls, unsafe w(data)[2])
    wr(cb(me) + cWaitTotal, rd(cb(me) + cWait)); wr(cb(me) + cAllocWaitTotal, rd(cb(me) + cAllocWait)); wr(cb(me) + cKernelTotal, rd(cb(me) + cKernel))
    let done = rd(runDoneAddress) + 1
    wr(runDoneAddress, done)
    if done == r.cores {
        summariseLoad(r)
        launch(rd(configAddress) + 1)
    }
    unsafe switchTo(me, idleThread(me), f)
}
