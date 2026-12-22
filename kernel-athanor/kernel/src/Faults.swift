// [BM] Milestone 5: zero-fill page faults through `lib/memory`'s page index (S4's fault load).
// A domain's memory object is a `Pages` index of height 2 (a 2 MiB window at VA 0xC0000000, 512
// pages per leaf node). The hardware table is only a CACHE of the index: a fault at an unmapped
// page asks `Pages.writable`, which fills the hole with a zeroed frame from the allocator, and the
// kernel writes that frame into the domain's level-3 table. `reset` (svc 8) drops the object and
// the table, which frees every frame: a fault load that never runs out.
import KernelC

let faultRegion: UInt64 = 0xC000_0000
let faultPages: UInt64 = 512
let tableStride: UInt64 = 16384                     // a domain's tables: l1, l2 (2 GiB), l2 (3 GiB), l3
func l3(_ d: UInt64) -> UInt64 { tablesBase + d * tableStride + 12288 }
let domObject: UInt64 = 8, domObjectLock: UInt64 = 96

/// Takes what protects domain `d`'s memory object: the one kernel lock, or (the split) the object's own.
func objectLock(_ d: UInt64) -> UInt64 {
    let kind = rd(lockKindAddress)
    if kind == 2 { unsafe NativeWorld.lock(unsafe raw(dom(d) + domObjectLock)); return 2 }
    return kernelLock()
}
func objectUnlock(_ d: UInt64, _ kind: UInt64) {
    if kind == 2 { unsafe NativeWorld.unlock(unsafe raw(dom(d) + domObjectLock)) } else { kernelUnlock(kind) }
}

func newObject(_ d: UInt64) {
    let obj = KPages.create(height: 2)
    if obj == 0 { fatal("out of frames: object") }
    wr(dom(d) + domObject, UInt64(obj))
    var i: UInt64 = 0
    while i < 512 { wr(l3(d) + i * 8, 0); i += 1 }
}

/// A data abort from EL0 (translation fault in the fault window): fill the page, return to retry.
func handleFault(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) -> Bool {
    if rd(s5Active) != 0 { return unsafe s5Fault(me, f) }          // S5's board leg: a 1 GiB window of its own (S5.swift)
    let far = arch_far()
    if far < faultRegion || far >= faultRegion + faultPages * 4096 { return false }
    let entry = unsafe f[34]
    let d = rd(tcb(rd(cb(me) + cCurrent)) + tDomain)
    let t0 = arch_cntvct_fast()
    let kind = objectLock(d)
    let t1 = arch_cntvct_fast()
    let hold = rd(holdAddress)
    if hold != 0 { while arch_cntvct_fast() &- t1 < hold {} }
    let obj = UInt32(truncatingIfNeeded: rd(dom(d) + domObject))
    if obj == 0 { objectUnlock(d, kind); return false }
    let page = (far - faultRegion) >> 12
    let frame = KPages.writable(obj, page)
    if frame == 0 { fatal("out of frames: fault") }
    // a 4 KiB page: Normal WB, EL0 read/write, inner shareable, accessed, non-global, never executable
    wr(l3(d) + page * 8, framePA(frame) | 3 | (1 << 2) | (1 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54))
    arch_dsb_ishst()
    objectUnlock(d, kind)
    account(me, t0, t1, entry)
    return true
}

/// svc 8: drop the domain's pages (destroy the object, make a new one), unmap the window.
func resetMemory(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    let entry = unsafe f[34]
    let d = rd(tcb(rd(cb(me) + cCurrent)) + tDomain)
    let t0 = arch_cntvct_fast()
    let kind = objectLock(d)
    let t1 = arch_cntvct_fast()
    KPages.destroy(UInt32(truncatingIfNeeded: rd(dom(d) + domObject)))
    newObject(d)
    arch_dsb_ishst()
    objectUnlock(d, kind)
    arch_tlb_flush_asid(rd(dom(d)) >> 48)
    unsafe f[0] = 0
    account(me, t0, t1, entry)
}

/// Lock wait (t0 to t1) and kernel time (entry to now) of one kernel entry, on this core.
func account(_ me: UInt64, _ t0: UInt64, _ t1: UInt64, _ entry: UInt64) {
    wr(cb(me) + cWait, rd(cb(me) + cWait) &+ (t1 &- t0))
    wr(cb(me) + cKernel, rd(cb(me) + cKernel) &+ (arch_cntvct_fast() &- entry))
}

/// Gives back every memory object (between runs) and says whether any frame is left over.
func releaseMemory(cores: UInt64) -> UInt64 {
    var d: UInt64 = 0
    while d < 64 {
        let obj = rd(dom(d) + domObject)
        if obj != 0 { KPages.destroy(UInt32(truncatingIfNeeded: obj)); wr(dom(d) + domObject, 0) }
        d += 1
    }
    return framesInUse(cores)
}

/// Boot self-test on one core (EN-12: with its control). Zero-fill, the index, clone, break and
/// destroy must hand every frame back.
func memorySelfTest(cores: UInt64) {
    let base = framesInUse(cores)
    var ok = true
    let pages: [UInt64] = [0, 1, 511, 512, 513, 1000]
    let obj = KPages.create(height: 2)
    for p in pages {
        let f = KPages.writable(obj, p)
        if f == 0 || KPages.lookup(obj, p) != f { ok = false; continue }
        var k = 0
        while k < 512 { if KFrames.load(f, k) != 0 { ok = false }; k += 1 }    // zero-fill
        KFrames.store(f, 0, p + 1)
    }
    let dst = KPages.cloneBegin(obj)
    if dst == 0 { ok = false } else {
        var pos: UInt64 = 0
        while pos < KPages.positions(height: 2) { if !KPages.cloneStep(obj, pos) { ok = false }; pos += 1 }
        KPages.cloneEnd(obj)
        let w = KPages.writable(obj, 1)                                          // breaks a shared page
        KFrames.store(w, 0, 99)
        if KFrames.load(KPages.lookup(dst, 1), 0) != 2 { ok = false }            // the clone kept its page
        if KFrames.load(KPages.lookup(obj, 1), 0) != 99 { ok = false }
        if KFrames.load(KPages.lookup(dst, 513), 0) != 514 { ok = false }
        KPages.destroy(dst)
    }
    KPages.destroy(obj)
    let after = framesInUse(cores)
    // the control: one allocation never given back must be seen
    let leaked = KFrames.alloc()
    let seen = framesInUse(cores) == after + 1
    KFrames.free(leaked)
    console {
        putsRaw("memory: zero-fill, index, clone, break, destroy balance frames: ")
        putsRaw(ok && after == base ? "ok" : "FAIL"); putsRaw(" (in use "); putDecRaw(base); putsRaw(" -> "); putDecRaw(after); putsRaw(")\n")
        putsRaw("memory: control (a frame never freed) is seen: "); putsRaw(seen ? "ok\n" : "FAIL\n")
    }
}
