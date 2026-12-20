// [BM] Milestones 3-4: domains (own page table and ASID), threads whose whole saved state is one
// register frame, endpoints, call / reply_wait with and without DIRECT HANDOFF (S3), per-core run
// queues, ONE kernel lock (07 §5.3's default), idle cores waiting for work (S3 cross-core, S4).
//
// The model, kept as small as the questions allow:
//  - no per-thread kernel stack: a blocked thread's state is its 34-word frame in its control block.
//    A switch copies the outgoing frame out and the incoming frame onto the kernel stack, and the
//    common exit path returns into it.
//  - one kernel lock for calls and replies. Entry, lookup (handle -> endpoint, generation), the real
//    `CountedSlot.tryPin`/`unpin` of S2, the queue operations and the switch all run under it.
//  - each thread has a home core. Making a thread runnable at home puts it on this core's queue;
//    elsewhere on its home's queue, then kicks that core (sev). An idle core waits in the kernel with
//    `wfe`. THE KICK IS NOT AN IPI: no GIC is used, so "wake on another core" here is hvf's
//    wfe/sev, not an interrupt, and not a board's.
//  - handoff only when the woken thread's home is this core.
// Not here: several callers queuing on one endpoint, priority lending, timers, user pointers.
import KernelC

let kdata: UInt64 = ramBase + 0x0900_0000
let tablesBase: UInt64 = ramBase + 0x0A00_0000
let poolBase: UInt64 = ramBase + 0x1000_0000                  // domain d's 2 MiB of user memory: poolBase + d * 2 MiB
let idleDomain: UInt64 = 62
/// SPSR of every EL0 thread: EL0t with IRQs MASKED. A GIC SGI that wakes a core is only ever read with `arch_gic_ack` (Gic.swift); none
/// is taken as an exception, so a wake sent to a core that is running a thread costs that thread nothing. (A kernel with timers or device
/// interrupts unmasks this and gets a vector.)
let el0Spsr: UInt64 = 0x80

@inline(__always) func w(_ address: UInt64) -> UnsafeMutablePointer<UInt64> { unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))! }
@inline(__always) func raw(_ address: UInt64) -> UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))! }
@inline(__always) func rd(_ a: UInt64) -> UInt64 { unsafe w(a)[0] }
@inline(__always) func wr(_ a: UInt64, _ v: UInt64) { unsafe w(a)[0] = v }

// Layout of the kernel's data (zeroed RAM; every field a word)
func tcb(_ t: UInt64) -> UInt64 { kdata + t * 512 }              // 64 threads: frame +0 (34 words), state +288, domain +296, home +304
let tState: UInt64 = 288, tDomain: UInt64 = 296, tHome: UInt64 = 304
func dom(_ d: UInt64) -> UInt64 { kdata + 0x8000 + d * 256 }     // ttbr0 +0; handles +16: (endpoint, generation) x 4
func ep(_ e: UInt64) -> UInt64 { kdata + 0xC000 + e * 128 }      // S2 slot words +0..63; waiter+1 +64; caller+1 +72
let epWaiter: UInt64 = 64, epCaller: UInt64 = 72
let lockAddress: UInt64 = kdata + 0xE200      // the kernel lock, on a line of its own (milestone 9: idle cores' reads of the generation used to share it, +0.9 us a call)
let handoffAddress: UInt64 = kdata + 0xD008
let genAddress: UInt64 = kdata + 0xD010          // run generation: a new one is a command to every core
let runDoneAddress: UInt64 = kdata + 0xD018
let holdAddress: UInt64 = kdata + 0xD020         // ticks to spin inside the lock (the S4 control)
let startAddress: UInt64 = kdata + 0xD028
let deadlineAddress: UInt64 = kdata + 0xD030
let configAddress: UInt64 = kdata + 0xD038       // index into the run list
func cb(_ c: UInt64) -> UInt64 { kdata + 0x10000 + c * 0x400 }   // per core
let cCurrent: UInt64 = 0, cHead: UInt64 = 8, cTail: UInt64 = 16, cQueue: UInt64 = 24
let cWait: UInt64 = 128, cKernel: UInt64 = 136, cSeen: UInt64 = 144, cCalls: UInt64 = 152, cEnd: UInt64 = 160, cWaitTotal: UInt64 = 168, cKernelTotal: UInt64 = 176
let scratch: UInt64 = kdata + 0x14000
let lockKindAddress: UInt64 = kdata + 0xD040     // 0: test-and-set (lib/object's), 1: ticket
let noZeroAddress: UInt64 = kdata + 0xD058
let leanAddress: UInt64 = kdata + 0xE280        // 1: an idle thread's frame is not saved when its core is woken (milestone 8: it is only a loop on svc 7)
// milestone 9 (rules in spikes/s3-s4/PLAN.md): each on a 128-byte line of its own, so reading them shares nothing the call writes
let genPadAddress: UInt64 = kdata + 0xE000      // a copy of the run generation: idle cores read THIS when `padAddress` is 1 (E1)
let padAddress: UInt64 = kdata + 0xE080
let touchAddress: UInt64 = kdata + 0xE100       // 1: every idle wake also reads the lock's own line (E1's positive control)
let chkAddress: UInt64 = kdata + 0xE400         // 1: the client checks every reply (the milestone 11 blob, full-frame ABI)
let shortFrameAddress: UInt64 = kdata + 0xE380  // milestone 11: 1 = a call or reply saves and loads only x0-x3, x7, sp, elr, spsr; 2 = and poisons the registers it did not load
let peerAddress: UInt64 = kdata + 0xE300       // the server's core in a cross-core run (default 1; X2 of the S3 settling plan)
let pollAddress: UInt64 = kdata + 0xE180        // 1: cores 0 and 1 spin instead of sleeping, and a kick is nothing (E2)
let memoryRunAddress: UInt64 = kdata + 0xD050
let shortAddress: UInt64 = kdata + 0xD048        // 1: the frame LOAD of a switch is done after the lock is released
let ticketNext: UInt64 = kdata + 0xD080, ticketServing: UInt64 = kdata + 0xD0C0   // own cache lines

/// Takes the kernel lock; returns which kind it took, to hand to `kernelUnlock` (a run's last act,
/// `launch`, changes the kind while its caller still holds the lock).
func kernelLock() -> UInt64 {
    let kind = rd(lockKindAddress)
    if kind != 1 { unsafe NativeWorld.lock(unsafe raw(lockAddress)); return kind }    // kind 2: only for the rare paths
    let mine = unsafe NativeWorld.fetchAdd(unsafe raw(ticketNext), 1, .relaxed)
    while unsafe NativeWorld.load(unsafe raw(ticketServing), .acquire) != mine { }
    return 1
}
func kernelUnlock(_ kind: UInt64) {
    if kind != 1 { unsafe NativeWorld.unlock(unsafe raw(lockAddress)); return }
    unsafe NativeWorld.store(unsafe raw(ticketServing), rd(ticketServing) &+ 1, .release)
}

let stRunnable: UInt64 = 1, stWaitCall: UInt64 = 3, stWaitReply: UInt64 = 4
func idleThread(_ c: UInt64) -> UInt64 { 40 + c }

/// Milestone 12: the stored frame keeps sp, elr and spsr (logical words 31-33) in physical words 8-10, next to x0-x7, so the
/// short-frame ABI's eight words are two cache lines. Only these two functions know; the stack frame and the asm are unchanged.
func slot(_ i: UInt64) -> UInt64 { i >= 8 && i <= 10 ? i + 23 : (i >= 31 && i <= 33 ? i - 23 : i) }
func frameLoad(_ t: UInt64, _ i: UInt64) -> UInt64 { rd(tcb(t) + slot(i) * 8) }
func frameStore(_ t: UInt64, _ i: UInt64, _ v: UInt64) { wr(tcb(t) + slot(i) * 8, v) }

func fatal(_ why: StaticString) -> Never {
    putsRaw("athanor: PANIC: "); putsRaw(why); putsRaw("\n"); PanicRecord.end(); arch_psci_system_off()
}

// MARK: queues and switching

// Lock kind 2 is 07 §5.3's split: IPC under one lock PER ENDPOINT, the run queues under one lock per
// core (order: endpoint, then core). Kinds 0 and 1 keep one kernel lock over everything.
let coreLockOffset: UInt64 = 0x200
func coreLock(_ c: UInt64) { if rd(lockKindAddress) == 2 { unsafe NativeWorld.lock(unsafe raw(cb(c) + coreLockOffset)) } }
func coreUnlock(_ c: UInt64) { if rd(lockKindAddress) == 2 { unsafe NativeWorld.unlock(unsafe raw(cb(c) + coreLockOffset)) } }
let epLockOffset: UInt64 = 80

func enqueue(_ c: UInt64, _ t: UInt64) {
    let tail = rd(cb(c) + cTail)
    wr(cb(c) + cQueue + (tail & 7) * 8, t)
    wr(cb(c) + cTail, tail + 1)
}
func queued(_ c: UInt64) -> Bool { rd(cb(c) + cHead) != rd(cb(c) + cTail) }
func dequeue(_ c: UInt64) -> UInt64 {
    let head = rd(cb(c) + cHead)
    let t = rd(cb(c) + cQueue + (head & 7) * 8)
    wr(cb(c) + cHead, head + 1)
    return t
}
/// The next thread to run on `c`: its queue, else its idle thread.
func pickNext(_ c: UInt64) -> UInt64 {
    coreLock(c)
    let t = queued(c) ? dequeue(c) : idleThread(c)
    coreUnlock(c)
    return t
}

func makeRunnable(_ t: UInt64, _ me: UInt64) {
    wr(tcb(t) + tState, stRunnable)
    let home = rd(tcb(t) + tHome)
    coreLock(home)
    enqueue(home, t)
    coreUnlock(home)
    if home != me { trace(2, arch_cntvct_fast()); kick(home); trace(3, arch_cntvct_fast()) }   // the kick: wfe/sev or a GIC SGI, as the run says
}

/// Leave `me`'s current thread (its state set) for `next`: the saved frame of `next` replaces the one
/// on the kernel stack, and so does the address space.
func switchTo(_ me: UInt64, _ next: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    unsafe saveCurrent(me, f); unsafe loadNext(me, next, f)
}
/// The outgoing frame goes into its control block: under the lock, because another core may reply to
/// the thread (write its saved frame) the moment the lock is released.
func saveCurrent(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    let cur = rd(cb(me) + cCurrent)
    if rd(shortFrameAddress) != 0 {                // the short-frame ABI: arguments and the three words the return needs
        frameStore(cur, 0, unsafe f[0]); frameStore(cur, 1, unsafe f[1]); frameStore(cur, 2, unsafe f[2]); frameStore(cur, 3, unsafe f[3])
        frameStore(cur, 7, unsafe f[7]); frameStore(cur, 31, unsafe f[31]); frameStore(cur, 32, unsafe f[32]); frameStore(cur, 33, unsafe f[33])
        if rd(shortFrameAddress) == 4 { frameStore(cur, 16, unsafe f[16]) }      // the 3-line control: one more word, from a third line
        return
    }
    var i: UInt64 = 0
    while i < 34 { frameStore(cur, i, unsafe f[Int(i)]); i += 1 }
}
/// The incoming frame goes onto the kernel stack. `next` is this core's alone once chosen, so this
/// needs no lock; the "short" variant does it after releasing it.
func loadNext(_ me: UInt64, _ next: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    if rd(shortFrameAddress) != 0 {
        unsafe f[0] = frameLoad(next, 0); unsafe f[1] = frameLoad(next, 1); unsafe f[2] = frameLoad(next, 2); unsafe f[3] = frameLoad(next, 3)
        unsafe f[7] = frameLoad(next, 7); unsafe f[31] = frameLoad(next, 31); unsafe f[32] = frameLoad(next, 32); unsafe f[33] = frameLoad(next, 33)
        if rd(shortFrameAddress) == 4 { unsafe f[16] = frameLoad(next, 16) }
        if rd(shortFrameAddress) == 2 {            // the control: whatever the short frame did not load is garbage, so a client that relied on it fails
            var k = 4
            while k < 31 { if k != 7 { unsafe f[k] = 0xdead_0000_0000_0000 | UInt64(k) }; k += 1 }
        }
        if rd(shortFrameAddress) == 3 { unsafe f[2] = 0xdead }       // the check's own control: an argument is wrong, so the client's reply check MUST count mismatches
    } else {
        var i: UInt64 = 0
        while i < 34 { unsafe f[Int(i)] = frameLoad(next, i); i += 1 }
    }
    wr(cb(me) + cCurrent, next)
    arch_set_ttbr0(rd(dom(rd(tcb(next) + tDomain))))
}

func handleOf(_ d: UInt64, _ h: UInt64) -> (endpoint: UInt64, generation: UInt64) {
    (rd(dom(d) + 16 + h * 16), rd(dom(d) + 16 + h * 16 + 8))
}

// MARK: system calls (run under the kernel lock)

/// Returns the thread to continue, or `noSwitch` (the call failed; its status is in x0).
let noSwitch: UInt64 = ~0
func sysCall(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) -> UInt64 {
    let cur = rd(cb(me) + cCurrent)
    let d = rd(tcb(cur) + tDomain)
    let (e, gen) = handleOf(d, unsafe f[0])
    let slot = unsafe raw(ep(e))
    if !(unsafe CountedSlot<NativeWorld, SoundPins>.tryPin(slot, gen: gen)) { unsafe f[0] = 1; return noSwitch }   // revoked
    let server = rd(ep(e) + epWaiter)
    if server == 0 { unsafe CountedSlot<NativeWorld, SoundPins>.unpin(slot); unsafe f[0] = 2; return noSwitch }     // would block: not built
    let s = server - 1
    wr(ep(e) + epWaiter, 0)
    wr(ep(e) + epCaller, cur + 1)
    // the request into the server's saved frame: x0 = status 0, x1-x3 = the message
    frameStore(s, 0, 0); frameStore(s, 1, unsafe f[1]); frameStore(s, 2, unsafe f[2]); frameStore(s, 3, unsafe f[3])
    wr(tcb(cur) + tState, stWaitReply)
    var next: UInt64
    if rd(handoffAddress) != 0 && rd(tcb(s) + tHome) == me {
        wr(tcb(s) + tState, stRunnable); next = s                   // direct handoff
    } else {
        makeRunnable(s, me); next = pickNext(me)
    }
    unsafe saveCurrent(me, f)
    unsafe CountedSlot<NativeWorld, SoundPins>.unpin(slot)
    return next
}

func sysReplyWait(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) -> UInt64 {
    let cur = rd(cb(me) + cCurrent)
    let d = rd(tcb(cur) + tDomain)
    let (e, gen) = handleOf(d, unsafe f[0])
    let slot = unsafe raw(ep(e))
    if !(unsafe CountedSlot<NativeWorld, SoundPins>.tryPin(slot, gen: gen)) { unsafe f[0] = 1; return noSwitch }
    var next: UInt64 = 0
    var haveNext = false
    if unsafe f[7] == 0 {                                           // reply to the caller
        let caller = rd(ep(e) + epCaller)
        if caller == 0 { unsafe CountedSlot<NativeWorld, SoundPins>.unpin(slot); unsafe f[0] = 3; return noSwitch }
        let c = caller - 1
        wr(ep(e) + epCaller, 0)
        frameStore(c, 0, 0); frameStore(c, 1, unsafe f[1]); frameStore(c, 2, unsafe f[2]); frameStore(c, 3, unsafe f[3])
        if rd(handoffAddress) != 0 && rd(tcb(c) + tHome) == me {
            wr(tcb(c) + tState, stRunnable); next = c; haveNext = true
        } else {
            makeRunnable(c, me)
        }
    }
    wr(ep(e) + epWaiter, cur + 1)                                   // now wait for the next call
    wr(tcb(cur) + tState, stWaitCall)
    if !haveNext { next = pickNext(me) }
    unsafe saveCurrent(me, f)
    unsafe CountedSlot<NativeWorld, SoundPins>.unpin(slot)
    return next
}

/// Idle (svc #7 from the idle thread): wait, WITHOUT the lock, for work or for a new run.
func sysIdle(_ me: UInt64, _ f: UnsafeMutablePointer<UInt64>) {
    while true {
        let seenGen = rd(padAddress) != 0 ? unsafe NativeWorld.load(raw(genPadAddress), .acquire) : rd(genAddress)   // E1: a line of its own
        if rd(touchAddress) != 0 { wr(scratch + 0x2000 + me * 128, rd(lockAddress + 8)) }   // E1's control: share the lock's line on purpose (the store keeps the load: it was optimised away once, see PLAN.md)
        if seenGen != rd(cb(me) + cSeen) { joinRun(me) }                   // returns if this core takes no part
        if queued(me) { break }
        idleWait()
    }
    trace(5, arch_cntvct_fast())
    let kind = rd(lockKindAddress) == 2 ? 2 : kernelLock()
    coreLock(me)
    var next = noSwitch
    if queued(me) { next = dequeue(me) }
    coreUnlock(me)
    trace(7, arch_cntvct_fast())
    if next != noSwitch {
        if rd(traceOnAddress) == 1 {                  // the diagnostic: read the five lines of the frame about to be written, and time that apart
            let cur = rd(cb(me) + cCurrent)
            var sink: UInt64 = 0
            var k: UInt64 = 0
            while k < 5 { sink &+= rd(tcb(cur) + k * 64); k += 1 }
            wr(scratch + 0x1000 + me * 8, sink)       // keep the loads
            trace(9, arch_cntvct_fast())
        }
        if rd(leanAddress) == 0 || rd(cb(me) + cCurrent) != idleThread(me) { unsafe saveCurrent(me, f) }   // lean: an idle thread has no state to save
        trace(8, arch_cntvct_fast())
        unsafe loadNext(me, next, f)
    }
    if kind != 2 { kernelUnlock(kind) }
    trace(6, arch_cntvct_fast())
}

// MARK: domains

func buildTable(_ d: UInt64) {
    let base = tablesBase + d * tableStride
    let l1 = unsafe w(base), l2 = unsafe w(base + 4096), l2b = unsafe w(base + 8192), l3t = unsafe w(base + 12288)
    var i = 0
    while i < 512 { unsafe l1[i] = 0; unsafe l2[i] = 0; unsafe l2b[i] = 0; unsafe l3t[i] = 0; i += 1 }
    unsafe l1[3] = (base + 8192) | 3                                                                      // [3,4) GiB: the fault window
    unsafe l2b[0] = (base + 12288) | 3
    unsafe l1[0] = 0x0000_0000 | 1 | (0 << 2) | (1 << 10) | (2 << 8) | (1 << 53) | (1 << 54)             // device
    #if BOARD
    unsafe l1[1] = 0x4000_0000 | 1 | (0 << 2) | (1 << 10) | (2 << 8) | (1 << 53) | (1 << 54)              // [1,2) GiB: device (the PCIe windows)
    #endif
    unsafe l1[Int(ramBase >> 30)] = (ramBase & ~0x3fff_ffff) | 1 | (1 << 2) | (1 << 10) | (3 << 8)         // kernel RAM
    unsafe l1[2] = (base + 4096) | 3                                                     // [2,3) GiB: a table
    // its first 2 MiB: this domain's memory, EL0 read/write/execute, ASID-tagged, never executed by the kernel
    unsafe l2[0] = (poolBase + d * 0x20_0000) | 1 | (1 << 2) | (1 << 6) | (1 << 10) | (1 << 11) | (3 << 8) | (1 << 53)
    wr(dom(d), base | ((d + 1) << 48))
}

func load(_ start: UInt64, _ end: UInt64, domain d: UInt64) {
    let physical = poolBase + d * 0x20_0000
    let src = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(start))!
    let dst = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(physical))!
    var i = 0
    while i < Int(end - start) { unsafe dst[i] = unsafe src[i]; i += 1 }
    arch_sync_icache(physical, end - start)
}

func setupKernelObjects() {
    var d: UInt64 = 0
    while d < 33 { buildTable(d); d += 1 }
    buildTable(idleDomain)
    load(arch_idle_blob_start(), arch_idle_blob_end(), domain: idleDomain)
    var c: UInt64 = 0
    while c < 16 {
        let t = idleThread(c)
        frameStore(t, 31, 0x8018_0000); frameStore(t, 32, 0x8000_0000); frameStore(t, 33, el0Spsr)
        wr(tcb(t) + tDomain, idleDomain); wr(tcb(t) + tHome, c)
        c += 1
    }
    wr(allocBumpAddress, 1)                            // frame numbers start at 1; 0 means none
    arch_tlb_flush_all()
}

/// A core with nothing to run: continue its idle thread (EL0, in the idle domain).
func enterIdle(_ me: UInt64) -> Never {
    // Core 0 ran milestone 2 through the boot table, whose user block is GLOBAL: a TLB entry for it
    // would answer for every ASID and run that program in the idle domain (found as a sporadic EL0
    // undefined instruction; the same bug as milestone 3's). Flush before the first domain runs.
    arch_tlb_flush_all()
    wr(cb(me) + cCurrent, idleThread(me))
    arch_set_ttbr0(rd(dom(idleDomain)))
    unsafe arch_resume(unsafe w(tcb(idleThread(me))))
}

// MARK: runs

// kind: 0 = S3 same core (the milestone-3 client), 1 = S3 cross core, 2 = load (S4's call-heavy load)
struct Run { var kind: UInt64; var cores: UInt64; var hold: UInt64; var ticket: UInt64 = 2; var short: UInt64 = 1; var calls: UInt64 = 0; var noZero: UInt64 = 0; var ipi: UInt64 = 0; var trace: UInt64 = 0; var lean: UInt64 = 0; var pad: UInt64 = 0; var touch: UInt64 = 0; var poll: UInt64 = 0; var peer: UInt64 = 1; var sf: UInt64 = 0; var chk: UInt64 = 0
    var pairs: UInt64 { kind >= 2 && kind <= 3 ? cores : 1 } }          // cores that set up a client/server pair
func runBase(_ i: UInt64) -> Run {
    if i == 0 { return Run(kind: 0, cores: 1, hold: 0) }
    if i == 1 { return Run(kind: 1, cores: 2, hold: 0) }
    if i < 18 {                                  // 4 lock variants x cores 1, 2, 4, 8
        let v = (i - 2) / 4, n = (i - 2) % 4
        return Run(kind: 2, cores: 1 << n, hold: 0, ticket: v & 1, short: v >> 1)
    }
    if i < 22 {                                  // the split: a lock per endpoint, one per core
        return Run(kind: 2, cores: 1 << (i - 18), hold: 0, ticket: 2, short: 1)
    }
    if i == 22 { return Run(kind: 2, cores: 1, hold: 5, ticket: 0, short: 0) }     // controls: spin 5 ticks (~210 ns) inside the lock
    if i == 23 { return Run(kind: 2, cores: 4, hold: 5, ticket: 0, short: 0) }
    if i < 48 {                                  // memory: 2 locks x 3 mixes (0, 1, 4 calls per fault) x cores 1, 2, 4, 8
        let j = i - 24, n = j % 4, mix = (j / 4) % 3, lockKind = j / 12
        return Run(kind: 3, cores: 1 << n, hold: 0, ticket: lockKind == 0 ? 0 : 2, short: lockKind == 0 ? 0 : 1, calls: mixCalls(mix))
    }
    if i == 48 { return Run(kind: 3, cores: 1, hold: 5, ticket: 0, short: 0) }    // controls: 210 ns inside the ONE kernel lock (a private object lock cannot show contention)
    if i == 49 { return Run(kind: 3, cores: 4, hold: 5, ticket: 0, short: 0) }
    if i == 50 { return Run(kind: 3, cores: 1, hold: 0, ticket: 2, short: 1) }   // (the zeroing control that was here moved to the LAST index: it corrupts the allocator's index on purpose, so no memory run may follow it)
    if i >= 135 && i < 138 { return Run(kind: 4, cores: 1, hold: 0, ticket: 0, short: 0, calls: i == 135 ? 0 : (i == 136 ? 32 : 128)) }   // S5's board leg: D dense leaves of 512 (spikes/s5-clone/PLAN.md)
    if i == 138 { return Run(kind: 5, cores: 1, hold: 0, ticket: 0, short: 0) }                                  // S6's board leg, the probe (spikes/s6-dma/PLAN.md)
    if i == 139 { return Run(kind: 3, cores: 1, hold: 0, ticket: 2, short: 1, noZero: 1) }   // EN-12: the allocator skips zeroing; the client MUST read a non-zero page. THE LAST RUN.
    if i == 73 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, lean: 1, poll: 1) }                 // X1: polling and lean, untraced
    if i == 74 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, trace: 1, lean: 1, poll: 1) }       // X1 stamped
    if i >= 124 && i < 135 {                     // milestone 11: the short-frame call ABI (spikes/s3-s4/PLAN.md)
        switch i {
        case 124: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, lean: 1, poll: 1, sf: 1)               // polling + lean, untraced (baseline: run 73)
        case 125: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, trace: 1, lean: 1, poll: 1, sf: 1)     // stamped (baseline: run 74)
        case 126: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, lean: 1, poll: 1, sf: 2)               // the poison control: errors must still be 0
        case 127: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, sf: 1)                                 // `wfe`, all awake, untraced (baseline: run 1)
        case 128: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, trace: 1, sf: 1)                        // stamped
        case 129: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, lean: 1, poll: 1, sf: 3)
        case 130, 132: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, lean: 1, poll: 1, sf: 4)          // milestone 12: the 3-line control (twice)
        case 131: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, sf: 4)                                  // 3-line, `wfe`
        case 133: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, trace: 1, lean: 1, poll: 1, sf: 4)     // 3-line, stamped
        default: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, lean: 1, poll: 1, sf: 1)                // 134: the 2-line again, last (order check)               // the check's own control: MUST report mismatches
        }
    }
    if i >= 82 && i < 124 { return i % 2 == 0 ? Run(kind: 3, cores: 1, hold: 0, ticket: 2, short: 1) : Run(kind: 3, cores: 8, hold: 0, ticket: 2, short: 1) }   // 21 pairs: memory, fault-only, split locks, 1 then 8 cores (S4's line)
    if i >= 75 && i < 82 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, peer: i - 73) }           // X2: the server on core 2..8 (runs 75..81), all awake, untraced
    if i == 72 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, trace: 1, pad: 1, touch: 1) }   // E1's valid control (amendment): the padded copy AND the lock's line read back in
    if i >= 63 && i < 72 {                       // milestone 9 (the plan's E1, E2): see spikes/s3-s4/PLAN.md
        switch i {
        case 63: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, trace: 1, pad: 1)       // E1: all awake in wfe, bystanders read a private copy (baseline: run 53)
        case 64, 65, 66, 67: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: [3, 4, 6, 8][Int(i - 64)], trace: 1, pad: 1)   // the scaling table (baselines: runs 59-62)
        case 68: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, trace: 1, touch: 1)     // E1's control: bystanders read the lock's line on purpose
        case 69: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, pad: 1)                 // E1 without stamps (baseline: run 1)
        case 70: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, poll: 1)                // E2: cores 0 and 1 poll, the rest wfi
        case 71: return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, trace: 1, poll: 1)      // E2 with stamps
        default: break
        }
    }
    if i >= 59 && i < 63 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: [3, 4, 6, 8][Int(i - 59)], trace: 1) }   // milestone 8 scaling: cores 0..m-1 wait in wfe, the rest in wfi
    if i >= 56 && i < 59 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: i - 56, trace: 1, lean: 1) }   // the three modes again with the idle save skipped
    if i == 53 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 0, trace: 1) }   // milestone 8: the cross-core call with stamps, in each wake mode
    if i == 54 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 1, trace: 1) }
    if i == 55 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2, trace: 1) }
    if i == 52 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 2) }   // the same, the two active cores wake by wfe/sev and the rest sleep in wfi, so a `sev` reaches only them
    if i == 51 { return Run(kind: 1, cores: 2, hold: 0, ticket: 0, short: 0, ipi: 1) }   // milestone 7: S3 cross core again, the kick a GIC SGI
    return Run(kind: 99, cores: 0, hold: 0)
}
#if QUICK7
/// S6's board leg alone: run 138 (the probe) and the scenarios after it.
func run(_ k: UInt64) -> Run { runBase(k < 1 ? 138 + k : 999) }
#elseif QUICK6
/// S5's board leg alone: runs 135-137.
func run(_ k: UInt64) -> Run { runBase(k < 3 ? 135 + k : 999) }
#elseif QUICK5
/// S3 cross-core on the default structure (spikes/s3-s4/PLAN.md): full, short, full, short, short stamped, short + poison, short + corrupted x2 (the control). Checking client, `wfe`, all awake.
func run(_ k: UInt64) -> Run {
    if k >= 7 { return runBase(999) }
    var r = runBase(1)
    r.chk = 1
    switch k {
    case 0, 2: r.sf = 0
    case 1, 3: r.sf = 1
    case 4: r.sf = 1; r.trace = 1
    case 5: r.sf = 2
    default: r.sf = 3
    }
    return r
}
#elseif QUICK4
/// Phase 1 step 2 (spikes/s3-s4/PLAN.md): the S3 call under one lock (A), one lock with the load outside (B), the split (C), checking client; cross-core `wfe` (runs 0-5 here) and same-core (6-11), each A B C A B C.
func run(_ k: UInt64) -> Run {
    if k >= 12 { return runBase(999) }
    var r = runBase(k < 6 ? 1 : 0)
    let v = k % 3
#if NOCHK
    r.chk = 0                                     // the plain client of runs 0 and 1 (milestone 15's check of the flip)
#else
    r.chk = 1
#endif
    r.short = v >= 1 ? 1 : 0                      // explicit: the default is now the split (milestone 15)
    r.ticket = v == 2 ? 2 : 0
    return r
}
#elseif QUICK3
/// Phase 1 fault-path experiments: the 1-core and 8-core fault-only runs (82, 83) alternating, ten runs.
func run(_ k: UInt64) -> Run { runBase(k < 10 ? 82 + k % 2 : 999) }
#elseif QUICK2
/// The short-frame layout study (spikes/s3-s4/PLAN.md, milestone 12b): ten runs, numbered 0..9 here, are these base runs.
func studyMap(_ k: UInt64) -> UInt64 {
    switch k { case 0: return 1; case 1: return 73; case 2, 6: return 124; case 3, 7: return 130; case 4, 8: return 127; default: return 131 }
}
func run(_ k: UInt64) -> Run { runBase(k < 10 ? studyMap(k) : 999) }
#else
func run(_ i: UInt64) -> Run { runBase(i) }
#endif
#if QUICK7
let runCount: UInt64 = 1
#elseif QUICK6
let runCount: UInt64 = 3
#elseif QUICK5
let runCount: UInt64 = 7
#elseif QUICK4
let runCount: UInt64 = 12
#elseif QUICK3
let runCount: UInt64 = 10
#elseif QUICK2
let runCount: UInt64 = 10
#elseif QUICK
let runCount: UInt64 = 2                                    // the handoff build-variation study: runs 0 and 1 only
#else
let runCount: UInt64 = 140
#endif
func mixCalls(_ m: UInt64) -> UInt64 { m == 0 ? 0 : (m == 1 ? 1 : 4) }
nonisolated(unsafe) var coresOnline: UInt64 = 1

/// Starts run `i` (called with the kernel lock held, by whoever finished the last one).
func launch(_ i: UInt64) {
    kickWatchdog()
    var n = i
    while n < runCount && (run(n).cores > coresOnline || (run(n).ipi != 0 && rd(gicReadyAddress) != coresOnline) || run(n).ipi > coresOnline || run(n).peer >= coresOnline) { n += 1 }          // a run that needs more cores than exist is skipped
    if n < runCount { console { putsRaw("-> run "); putDecRaw(n); putsRaw("\n") } }
    if rd(memoryRunAddress) != 0 && rd(noZeroAddress) != 0 {
        // the zeroing control: its index holds stale words on purpose (nodes were not zeroed), so destroying
        // it would free wild frames. It is the last run; its frames are not counted.
        putsRaw("  frames after the zeroing control: not counted (its index is corrupted on purpose)\n")
        wr(memoryRunAddress, 0)
    }
    if rd(memoryRunAddress) != 0 {                 // the run before used memory objects: give them back, count what is left
        let left = releaseMemory(cores: coresOnline)
        console { putsRaw("  frames in use after the run's objects are destroyed: "); putDecRaw(left); putsRaw(left == 0 ? " (ok)\n" : " (LEAK)\n") }
        wr(memoryRunAddress, 0)
    }
    if n >= runCount { putsRaw("athanor: all runs done\n"); arch_psci_system_off() }
    let r = run(n)
    if r.kind == 5 { wr(configAddress, n); wr(memoryRunAddress, 1); s6Run(r); launch(n + 1); return }       // S6's board leg runs inline on this core (S6.swift)
    wr(configAddress, n); wr(runDoneAddress, 0); wr(holdAddress, r.hold); wr(handoffAddress, 0)
    wr(lockKindAddress, r.ticket); wr(shortAddress, r.short)
    wr(memoryRunAddress, r.kind == 3 || r.kind == 4 ? 1 : 0); wr(noZeroAddress, r.noZero); wr(wakeAddress, r.ipi); wr(leanAddress, r.lean); wr(padAddress, r.pad); wr(touchAddress, r.touch); wr(pollAddress, r.poll); wr(peerAddress, r.peer); wr(shortFrameAddress, r.sf); wr(chkAddress, r.chk); if r.trace == 1 { traceStart() }
    let now = arch_cntvct()
    let start = now + arch_cntfrq() / 50                                    // 20 ms from now: every core is ready
    wr(startAddress, start)
    wr(deadlineAddress, start + arch_cntfrq() * 3 / 10)                    // a 300 ms window
    unsafe NativeWorld.store(raw(genAddress), rd(genAddress) + 1, .release)
    unsafe NativeWorld.store(raw(genPadAddress), rd(genAddress), .release)       // after the generation, so a core that sees the copy sees the run
    kickAll(arch_core_index())
}

/// A core sees a new generation: take part in the run, or note it and stay idle.
func joinRun(_ me: UInt64) {
    wr(cb(me) + cSeen, rd(genAddress))
    let r = run(rd(configAddress))
    if me >= r.pairs { return }
    wr(cb(me) + cHead, 0); wr(cb(me) + cTail, 0)
    wr(cb(me) + cWait, 0); wr(cb(me) + cKernel, 0); wr(cb(me) + cAllocWait, 0)
    let client = 2 * me, server = 2 * me + 1
    // this core's pair: domains and endpoint `me`; the S3 cross-core run keeps the server on core 1
    buildTable(client); buildTable(server)
    arch_tlb_flush_all()
    if r.kind == 4 {
        load(arch_s5_client_start(), arch_s5_client_end(), domain: client)
        newObject(client)
        s5Setup(client, dense: r.calls)
        wr(dom(client) + domObjectLock, 0)
    } else if r.kind == 3 {
        load(arch_fault_client_start(), arch_fault_client_end(), domain: client)
        newObject(client)
        wr(dom(client) + domObjectLock, 0)
    } else {
        load(r.kind == 2 ? arch_load_client_start() : (r.sf != 0 || r.chk != 0 ? arch_client_short_blob_start() : arch_client_blob_start()), r.kind == 2 ? arch_load_client_end() : (r.sf != 0 || r.chk != 0 ? arch_client_short_blob_end() : arch_client_blob_end()), domain: client)
    }
    load(arch_server_blob_start(), arch_server_blob_end(), domain: server)
    var i: UInt64 = 0
    while i < 16 { wr(ep(me) + i * 8, 0); i += 1 }
    var which: UInt64 = 0
    while which < 2 {
        let t = client + which; which += 1
        wr(dom(t) + 16, me); wr(dom(t) + 24, 0)
        frameStore(t, 31, 0x8018_0000); frameStore(t, 32, 0x8000_0000); frameStore(t, 33, el0Spsr)
        for k: UInt64 in 0..<31 { frameStore(t, k, 0) }
        wr(tcb(t) + tDomain, t); wr(tcb(t) + tState, stRunnable)
        wr(tcb(t) + tHome, me)
    }
    if r.kind == 1 { wr(tcb(server) + tHome, r.peer) }
    // the client's parameters, in its own memory (data buffer at 0x80100000)
    let data = poolBase + client * 0x20_0000 + 0x10_0000
    wr(data, rd(startAddress)); wr(data + 8, rd(deadlineAddress)); wr(data + 16, 0); wr(data + 24, 0); wr(data + 32, r.calls)
    if r.kind == 1 {
        // the server waits on core 1; this core's client starts once it does
        enqueue(r.peer, server); kick(r.peer)
        let t0 = arch_cntvct()
        var reported = false
        while rd(ep(me) + epWaiter) == 0 {           // polls (no wfe: a missed event must not hide a hang), and says so if it waits
            if !reported && arch_cntvct() &- t0 > arch_cntfrq() * 2 {
                reported = true
                console {
                    putsRaw("STUCK: the server never reached its endpoint. core "); putDecRaw(r.peer); putsRaw(": gen seen "); putDecRaw(rd(cb(r.peer) + cSeen))
                    putsRaw(" of "); putDecRaw(rd(genAddress)); putsRaw(", head "); putDecRaw(rd(cb(r.peer) + cHead))
                    putsRaw(" tail "); putDecRaw(rd(cb(r.peer) + cTail)); putsRaw(" current "); putDecRaw(rd(cb(r.peer) + cCurrent))
                    putsRaw(" online "); putDecRaw(coresOnline); putsRaw("\n")
                }
            }
        }
        switchToFirst(me, client)
    }
    enqueue(me, client)                       // the client waits its turn; the server runs first and waits at the endpoint
    wr(cb(me) + cCurrent, server)
    arch_set_ttbr0(rd(dom(server)))
    unsafe arch_resume(unsafe w(tcb(server)))
}
func switchToFirst(_ me: UInt64, _ t: UInt64) -> Never {
    wr(cb(me) + cCurrent, t)
    arch_set_ttbr0(rd(dom(rd(tcb(t) + tDomain))))
    unsafe arch_resume(unsafe w(tcb(t)))
}
