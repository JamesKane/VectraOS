// [BM] S5's board leg (spikes/s5-clone/PLAN.md): a 1 GiB memory object, cloned by sharing index nodes, with the cost, the
// rule-2 check and the first-write samples measured on the board. A run of kind 4 owns ONE domain whose hardware window is
// 1 GiB (a level-2 table of 512 entries, each a level-3 table of 512 pages, attached lazily and ZEROED when attached), so
// "dropping the source's writable translations in whole subtrees" (04 §6) is one store per 2 MiB and a flush by ASID.
// System calls of the S5 client: 9 clone(mode), 10 verify(scenario), 11 mark(class), 13 destroy the clone; 6 reports.
import KernelC

let s5Active = kdata + 0xE500, s5Dst = kdata + 0xE508, s5Class = kdata + 0xE510, s5Rep = kdata + 0xE518
let s5Dropped = kdata + 0xE520, s5Dense = kdata + 0xE528
let s5ClassCount = kdata + 0xE530                       // 4 words, by class
let s5Result = kdata + 0xE560                           // verify: per scenario (0 proper, 1 no drop, 2 no flush): violations, source wrong, pages checked
let s5L3Base: UInt64 = ramBase + 0x0E00_0000            // the 512 level-3 tables of the window
let s5Buf: UInt64 = ramBase + 0x0E20_0000               // class c samples at +c*0x2000 (1024 words); clone timings, component c, at +0x8000 + c*0x400
let s5Window: UInt64 = 0xC000_0000
let s5Pages: UInt64 = 262_144                           // 1 GiB at 4 KiB
let s5Reps: UInt64 = 11

func s5L2(_ d: UInt64) -> UInt64 { tablesBase + d * tableStride + 8192 }       // the domain's level-2 table for [3,4) GiB

func s5Setup(_ client: UInt64, dense: UInt64) {
    var i: UInt64 = 0
    while i < 512 { wr(s5L2(client) + i * 8, 0); i += 1 }                      // nothing attached: every first access faults and attaches
    wr(s5Active, 1); wr(s5Dst, 0); wr(s5Class, 0); wr(s5Rep, 0); wr(s5Dropped, 0); wr(s5Dense, dense)
    i = 0; while i < 4 { wr(s5ClassCount + i * 8, 0); i += 1 }
    i = 0; while i < 9 { wr(s5Result + i * 8, 0); i += 1 }
}

/// A data abort in the S5 window: fill the page (breaking shared nodes and pages as the index says), attach the page's level-3
/// table if the subtree was dropped (zeroing it first: it holds stale translations), install the entry. Times the fault.
func s5Fault(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) -> Bool {
    let far = arch_far()
    if far < s5Window || far >= s5Window + s5Pages * 4096 { return false }
    let entry = unsafe f[34]
    let d = rd(tcb(rd(cb(me) + cCurrent)) + tDomain)
    let obj = UInt32(truncatingIfNeeded: rd(dom(d) + domObject))
    let page = (far - s5Window) >> 12
    let frame = KPages.writable(obj, page)
    if frame == 0 { fatal("out of frames: s5 fault") }
    let k = page >> 9
    let l2e = s5L2(d) + k * 8
    let l3t = s5L3Base + k * 4096
    if rd(l2e) & 1 == 0 {
        var i: UInt64 = 0
        while i < 512 { wr(l3t + i * 8, 0); i += 1 }
        wr(l2e, l3t | 3)
    }
    wr(l3t + (page & 511) * 8, framePA(frame) | 3 | (1 << 2) | (1 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54))
    arch_dsb_ishst()
    let c = rd(s5Class)
    if c != 0 {
        let n = rd(s5ClassCount + c * 8)
        if n < 1024 { wr(s5Buf + c * 0x2000 + n * 8, arch_cntvct_fast() &- entry); wr(s5ClassCount + c * 8, n + 1) }
    }
    return true
}

/// svc 9: clone the domain's 1 GiB object. mode 0: drop the source's translations (every attached subtree) and flush by ASID,
/// then the steps. mode 1 (control A): neither. mode 2 (control B): drop, no flush. The times of each part are kept.
func s5Clone(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    let mode = unsafe f[0]
    let d = rd(tcb(rd(cb(me) + cCurrent)) + tDomain)
    let obj = UInt32(truncatingIfNeeded: rd(dom(d) + domObject))
    let t0 = arch_cntvct_fast()
    let dst = KPages.cloneBegin(obj)
    if dst == 0 { fatal("s5: cloneBegin failed") }
    let t1 = arch_cntvct_fast()
    var dropped: UInt64 = 0
    if mode != 1 {
        var k: UInt64 = 0
        while k < 512 { let e = s5L2(d) + k * 8; if rd(e) & 1 != 0 { wr(e, 0); dropped += 1 }; k += 1 }
        arch_dsb_ishst()
    }
    let t2 = arch_cntvct_fast()
    if mode == 0 { arch_tlb_flush_asid(rd(dom(d)) >> 48) }
    let t3 = arch_cntvct_fast()
    var pos: UInt64 = 0
    let n = KPages.positions(height: 2)
    while pos < n { if !KPages.cloneStep(obj, pos) { fatal("s5: cloneStep failed") }; pos += 1 }
    let t4 = arch_cntvct_fast()
    KPages.cloneEnd(obj)
    let t5 = arch_cntvct_fast()
    let rep = rd(s5Rep)
    if rep < 128 && mode == 0 {
        wr(s5Buf + 0x8000 + 0 * 0x400 + rep * 8, t1 &- t0); wr(s5Buf + 0x8000 + 1 * 0x400 + rep * 8, t2 &- t1)
        wr(s5Buf + 0x8000 + 2 * 0x400 + rep * 8, t3 &- t2); wr(s5Buf + 0x8000 + 3 * 0x400 + rep * 8, t4 &- t3)
        wr(s5Buf + 0x8000 + 4 * 0x400 + rep * 8, t5 &- t4); wr(s5Buf + 0x8000 + 5 * 0x400 + rep * 8, t5 &- t0)
        wr(s5Rep, rep + 1)
    }
    wr(s5Dropped, dropped); wr(s5Dst, UInt64(dst))
    unsafe f[0] = 0
}

/// svc 13: give the clone back.
func s5Destroy(_ f: UnsafeMutablePointer<UInt64>) {
    let dst = rd(s5Dst)
    if dst != 0 { KPages.destroy(UInt32(truncatingIfNeeded: dst)); wr(s5Dst, 0) }
    unsafe f[0] = 0
}

/// svc 10: after the program wrote "new" (idx | 1 << 40) into word 0 of page 0 of every leaf and page 1 of every dense leaf:
/// the clone must still hold "old" (idx + 1) there, and the source must hold "new". Counts the violations.
func s5Verify(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    let scenario = unsafe f[0]
    let d = rd(tcb(rd(cb(me) + cCurrent)) + tDomain)
    let obj = UInt32(truncatingIfNeeded: rd(dom(d) + domObject))
    let dst = UInt32(truncatingIfNeeded: rd(s5Dst))
    let dense = rd(s5Dense)
    var violations: UInt64 = 0, sourceWrong: UInt64 = 0, checked: UInt64 = 0
    var leaf: UInt64 = 0
    while leaf < 512 {
        var j: UInt64 = 0
        while j < (leaf < dense ? 2 : 1) {
            let idx = leaf * 512 + j
            let fc = KPages.lookup(dst, idx)
            if fc == 0 || KFrames.load(fc, 0) != idx + 1 { violations += 1 }
            let fs = KPages.lookup(obj, idx)
            if fs == 0 || KFrames.load(fs, 0) != idx | (1 << 40) { sourceWrong += 1 }
            checked += 1; j += 1
        }
        leaf += 1
    }
    if scenario < 3 { wr(s5Result + scenario * 24, violations); wr(s5Result + scenario * 24 + 8, sourceWrong); wr(s5Result + scenario * 24 + 16, checked) }
    unsafe f[0] = violations
}

func s5Stat(_ base: UInt64, _ n: UInt64) -> (UInt64, UInt64, UInt64) {
    if n == 0 { return (0, 0, 0) }
    let s = unsafe summarise(unsafe w(base), Int(n))
    return (s.median, s.min, s.max)
}

func s5Report(_ r: Run) {
    let freq = arch_cntfrq()
    func ns10(_ t: UInt64) -> UInt64 { tenthsNs(t, calls: 1, freq: freq) }
    let reps = rd(s5Rep)
    let dense = rd(s5Dense)
    console {
        putsRaw("S5 board leg: 1 GiB of index, "); putDecRaw(dense); putsRaw(" dense leaves ("); putDecRaw(dense * 512 + (512 - dense)); putsRaw(" backed pages), ")
        putDecRaw(reps); putsRaw(" clones; times in ns (median, max over the clones):\n")
    }
    var comp: UInt64 = 0
    var totalMedian: UInt64 = 0, totalMax: UInt64 = 0
    while comp < 6 {
        let s = s5Stat(s5Buf + 0x8000 + comp * 0x400, reps)
        if comp == 5 { totalMedian = ns10(s.0); totalMax = ns10(s.2) }
        console {
            putsRaw(comp == 0 ? "  cloneBegin            " : comp == 1 ? "  drop subtrees         " : comp == 2 ? "  TLB flush (by ASID)   " : comp == 3 ? "  512 cloneStep         " : comp == 4 ? "  cloneEnd              " : "  TOTAL                 ")
            putTenths(ns10(s.0)); putsRaw("  max "); putTenths(ns10(s.2)); putsRaw("\n")
        }
        comp += 1
    }
    let c1 = s5Stat(s5Buf + 0x2000, rd(s5ClassCount + 8)), c2 = s5Stat(s5Buf + 0x4000, rd(s5ClassCount + 16)), c3 = s5Stat(s5Buf + 0x6000, rd(s5ClassCount + 24))
    console {
        putsRaw("  subtrees dropped in the last clone: "); putDecRaw(rd(s5Dropped)); putsRaw("\n")
        putsRaw("  first write, full shared leaf (512 children), n "); putDecRaw(rd(s5ClassCount + 8)); putsRaw(": "); putTenths(ns10(c1.0)); putsRaw(" ns (min "); putTenths(ns10(c1.1)); putsRaw(" max "); putTenths(ns10(c1.2)); putsRaw(")\n")
        putsRaw("  normal break (shared page, private leaf),        n "); putDecRaw(rd(s5ClassCount + 16)); putsRaw(": "); putTenths(ns10(c2.0)); putsRaw(" ns (min "); putTenths(ns10(c2.1)); putsRaw(" max "); putTenths(ns10(c2.2)); putsRaw(")\n")
        putsRaw("  first write, shared leaf of 1 child,             n "); putDecRaw(rd(s5ClassCount + 24)); putsRaw(": "); putTenths(ns10(c3.0)); putsRaw(" ns (min "); putTenths(ns10(c3.1)); putsRaw(" max "); putTenths(ns10(c3.2)); putsRaw(")\n")
        if c2.0 != 0 {
            putsRaw("  ratio to a normal break: full leaf "); putTenths(c1.0 * 10 / c2.0); putsRaw("x, 1-child leaf "); putTenths(c3.0 * 10 / c2.0); putsRaw("x\n")
        }
        putsRaw("  rule 2, proper clone (drop + flush): "); putDecRaw(rd(s5Result)); putsRaw(" violations of "); putDecRaw(rd(s5Result + 16)); putsRaw(" pages checked; the source wrong in "); putDecRaw(rd(s5Result + 8)); putsRaw("\n")
        putsRaw("  control A (no drop, no flush): "); putDecRaw(rd(s5Result + 24)); putsRaw(" violations of "); putDecRaw(rd(s5Result + 40)); putsRaw("; the source wrong in "); putDecRaw(rd(s5Result + 32)); putsRaw("\n")
        putsRaw("  control B (dropped, NOT flushed): "); putDecRaw(rd(s5Result + 48)); putsRaw(" violations of "); putDecRaw(rd(s5Result + 64)); putsRaw("; the source wrong in "); putDecRaw(rd(s5Result + 56)); putsRaw("\n")
        // the rules of spikes/s5-clone/PLAN.md
        let faultsOk = rd(s5ClassCount + 8) == dense && rd(s5ClassCount + 16) == dense && rd(s5ClassCount + 24) == 512 - dense
        putsRaw("  R1 1 GiB under 1 ms: median "); putTenths(totalMedian); putsRaw(" ns, max "); putTenths(totalMax); putsRaw(totalMedian <= 10_000_000 ? " ns: MET\n" : " ns: NOT met\n")
        putsRaw("  R2 rule 2: "); putsRaw(rd(s5Result) == 0 && rd(s5Result + 8) == 0 && faultsOk && rd(s5Result + 24) == rd(s5Result + 40) && rd(s5Result + 40) != 0 ? "SHOWN (0 violations, every write faulted, control A caught all)\n" : "NOT shown\n")
        putsRaw("  R3 first write <= 2 x a normal break: "); putsRaw(c2.0 == 0 ? "n/a (no dense leaf)\n" : (c1.0 <= 2 * c2.0 ? "met (full leaf)\n" : "NOT met (full leaf)\n"))
    }
}
