// [BM] Milestone 2: run one EL0 program and take its system calls. The measurement is the program's
// (it times its own batches with the counter); the kernel only answers the calls and reports.
import KernelC

let userBase: UInt64 = 0x20_0000_0000      // the user window's first GiB, which start.S maps onto the user block
let userData: UInt64 = 0x20_0010_0000
let userStackTop: UInt64 = 0x20_0020_0000

func startUser() -> Never {
    let start = arch_user_blob_start(), end = arch_user_blob_end()
    let n = end - start
    let src = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(start))!
    let dst = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(userBase))!
    var i = 0
    while i < Int(n) { unsafe dst[i] = unsafe src[i]; i += 1 }
    arch_sync_icache(userBase, n)
    arch_enter_user(userBase, userStackTop)
}

/// Median, min, max of `count` words at `p` (insertion sort in place).
func summarise(_ p: UnsafeMutablePointer<UInt64>, _ count: Int) -> (min: UInt64, median: UInt64, max: UInt64) {
    var i = 1
    while i < count {
        let v = unsafe p[i]; var j = i - 1
        while j >= 0 { let pj = unsafe p[j]; if pj <= v { break }; unsafe p[j + 1] = pj; j -= 1 }
        unsafe p[j + 1] = v; i += 1
    }
    return (unsafe p[0], unsafe p[count / 2], unsafe p[count - 1])
}

func putNs(_ ticks: UInt64, calls: UInt64, freq: UInt64) {
    let tenths = tenthsNs(ticks, calls: calls, freq: freq)      // ns x 10
    putDecRaw(tenths / 10); putc(46); putDecRaw(tenths % 10)
}

func reportNull(_ base: UnsafeMutablePointer<UInt64>, _ batches: Int, _ name: StaticString) {
    let s = unsafe summarise(base, batches)
    let freq = arch_cntfrq()
    putsRaw(name); putsRaw(": median "); putNs(s.median, calls: 100_000, freq: freq)
    putsRaw(" ns/call  min "); putNs(s.min, calls: 100_000, freq: freq)
    putsRaw("  max "); putNs(s.max, calls: 100_000, freq: freq)
    putsRaw("  ("); putDecRaw(UInt64(batches)); putsRaw(" batches of 100000)\n")
}

@_cdecl("kernel_sync_lower")
public func kernelSyncLower(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64, _ disr: UInt64) {
    if abiMode == 3, disr >> 31 & 1 != 0 {                                                     // an SError deferred at entry: the thread's fault, before what it asked
        if esr >> 26 == 0x15 { unsafe frame[32] &-= 4 }                                         // a call is made again if the thread is resumed
        unsafe serrorTrap(frame, syndrome: deferredSError(disr)); return
    }
    if abiMode == 3 { unsafe threadTrap(frame, esr); return }                                  // the thread test (ThreadTest.swift)
    if abiMode == 2, esr >> 26 == 0x24 {
        let dfsc = esr & 0x3f
        vmFault(UInt64(UInt(bitPattern: frame)), address: arch_far(), write: esr & (1 << 6) != 0, translation: dfsc >= 4 && dfsc <= 7); return
    }          // the address-space test (VmTest.swift)
    if abiMode != 0, esr >> 26 == 0x15 { abiSyscall(UInt64(UInt(bitPattern: frame))); return }          // the ABI test (AbiTest.swift)
    if esr >> 26 == 0x24, unsafe handleFault(arch_core_index(), frame) { return }     // a zero-fill fault: retry the access
    if esr >> 26 != 0x15 {                    // not an SVC from AArch64
        let elr = unsafe frame[32]
        putsRaw("EL0 fault: esr "); putHexRaw(esr); putsRaw(" elr "); putHexRaw(elr)
        putsRaw(" core "); putDecRaw(arch_core_index()); putsRaw(" x8 "); putDecRaw(unsafe frame[8]); putsRaw("\n")
        arch_psci_system_off()
    }
    let me = arch_core_index()
    if esr >> 26 == 0x24 {}                   // (data aborts are taken above)
    switch unsafe frame[8] {                  // x8
    case 0: unsafe frame[0] = 0               // null
    case 2:                                   // null plus a spin of 1 us of counter ticks
        let t = arch_cntvct()
        let ticks = arch_cntfrq() / 1_000_000
        while arch_cntvct() &- t < ticks {}
        unsafe frame[0] = 0
    case 3, 4:
        let entry = unsafe frame[34]
        let t0 = arch_cntvct_fast()
        let split = rd(lockKindAddress) == 2
        var epIndex: UInt64 = 0
        var kind: UInt64 = 0
        if split {                                   // 07 §5.3 step 2: this call's endpoint, nothing else
            let cur = rd(cb(me) + cCurrent)
            epIndex = handleOf(rd(tcb(cur) + tDomain), unsafe frame[0]).endpoint
            unsafe NativeWorld.lock(unsafe raw(ep(epIndex) + epLockOffset))
        } else { kind = kernelLock() }
        let t1 = arch_cntvct_fast()
        trace(0, entry); trace(1, t1)
        let hold = rd(holdAddress)
        if hold != 0 { while arch_cntvct_fast() &- t1 < hold {} }   // the S4 control: a longer critical section
        let next = unsafe frame[8] == 3 ? unsafe sysCall(me, frame) : unsafe sysReplyWait(me, frame)
        let early = rd(shortAddress) == 0
        if next != noSwitch && early { unsafe loadNext(me, next, frame) }
        if split { unsafe NativeWorld.unlock(unsafe raw(ep(epIndex) + epLockOffset)) } else { kernelUnlock(kind) }
        if next != noSwitch && !early { unsafe loadNext(me, next, frame) }
        let t2 = arch_cntvct_fast()
        trace(4, t2)
        wr(cb(me) + cWait, rd(cb(me) + cWait) &+ (t1 &- t0))
        wr(cb(me) + cKernel, rd(cb(me) + cKernel) &+ (t2 &- entry))
    case 5:
        wr(handoffAddress, unsafe frame[0])
    case 6:
        let kind = kernelLock()
        unsafe finishClient(me, frame)
        kernelUnlock(kind)
    case 7:
        unsafe sysIdle(me, frame)
    case 8:
        unsafe resetMemory(me, frame)
    case 9: unsafe s5Clone(me, frame)                       // S5's board leg (S5.swift)
    case 10: unsafe s5Verify(me, frame)
    case 11: wr(s5Class, unsafe frame[0]); unsafe frame[0] = 0
    case 13: unsafe s5Destroy(frame)
    case 1:
        let batches = Int(unsafe frame[1])
        let a = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(unsafe frame[0]))!
        console {
            putsRaw("null syscall   "); unsafe reportNull(a, batches, "")
            putsRaw("null + 1 us    "); unsafe reportNull(a + 32, batches, "")
        }
        launch(0)
        enterIdle(0)
    default: unsafe frame[0] = ~0
    }
}
