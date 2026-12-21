// [BM] smpstress: the calls that cross between threads, run by several threads at once, so that on a machine with more than one core they run on
// different cores at the same moment. Every result is a count held against what it must be, and every wait is unbounded (the boot's limit is the
// only bound): nothing here is timed. The same checks hold on one core, where they test the same rules without the parallelism.
//   ipc     two servers and four clients on one endpoint: every reply is the one its call asked for
//   signal  two threads hand a bit back and forth through two Signals
//   addr    two threads hand a turn back and forth through addr_wait and addr_wake; a plain count kept by the turn's holder is never lost
//   lock    four threads add to a plain count under the floor's futex lock
//   kill    a child domain whose threads spin, and whose first thread makes and ends threads, is killed: it ends with the code, no thread left
//   unmap, protect, shrink
//           four threads touch eight pages while another unmaps them, makes them read only, or shrinks their Memory to two pages: each thread
//           faults once, on this program's own fault endpoint, and is resumed elsewhere (unmap: it ends; protect: it reads the pages on, and
//           finds what it wrote) or ended by the fault's verdict (shrink)
// Started as `smpstress spin` (user0 a page of shared memory) it is the child the kill check ends. Frames are counted by the kernel when userboot's
// domain ends (`0 frames leaked`).
import Sys

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var total = 0

func check(_ ok: Bool, _ what: StaticString, got: UInt64 = 0) {
    total += 1
    if ok { passed += 1 } else {
        Log.write("athanor: smpstress: FAILED: "); log(what)
        Log.write(" (got " + String(got) + ")\n")
    }
}

/// Eight words for a call's message, on the heap: the kernel reads and writes them by address while the call runs, which a local the compiler
/// may keep in registers would not see.
func callBuffer() -> UInt64 { UInt64(UInt(bitPattern: malloc(64)!)) }
func freeBuffer(_ b: UInt64) { free(UnsafeMutableRawPointer(bitPattern: UInt(b))) }
let pageBytes: UInt64 = 4096
let threads = 4
let rw = Prot.read | Prot.write

// MARK: waiting, unbounded

/// Adds one to a count other threads wait on, and wakes them.
func bump(_ word: UInt64) { _ = ath_add32(word, 1); _ = sys(Call.addrWake, word, 1 << 20) }

/// Waits until the count at `word` is at least `n`.
func waitAtLeast(_ word: UInt64, _ n: Int) {
    while true {
        let v = ath_load32(word)
        if Int(v) >= n { return }
        _ = sys(Call.addrWait, word, UInt64(v), 0, 0)
    }
}

/// Waits until the thread has ended, then closes its handle.
func join(_ t: UInt64) {
    var s = sys(Call.threadInfo, t)
    while s.status == 0, s.r1 != 4 { yieldSlice(); s = sys(Call.threadInfo, t) }
    _ = sys(Call.capClose, t)
}

func start(_ entry: @convention(c) (UInt64) -> Void, _ arg: UInt64) -> UInt64 {
    let t = startThread(entry, arg)
    check(t != 0, "a thread starts")
    return t
}

func reset(_ word: UInt64) { _ = ath_xchg32(word, 0) }

// MARK: ipc

let ipcRounds: UInt64 = 500
let ipcServers = 2
let stopTag: UInt64 = 0x5709
nonisolated(unsafe) var ipcEndpoint: UInt64 = 0
nonisolated(unsafe) var ipcWrong: UInt32 = 0
nonisolated(unsafe) var ipcServed: UInt32 = 0
nonisolated(unsafe) var ipcClientsDone: UInt32 = 0
nonisolated(unsafe) var ipcServersDone: UInt32 = 0

func ipcClient(_ slot: UInt64) {
    let buf = callBuffer()
    defer { freeBuffer(buf) }
    var i: UInt64 = 0
    while i < ipcRounds {
        let sent = slot << 32 | i
        store64(buf, sent)
        let r = sys(Call.ipcCall, ipcEndpoint, buf, 1, 0x100 + slot, 8)
        if r.status != 0 || r.r1 != 0x200 + slot || load64(buf) != sent ^ 0x5555 { _ = ath_add32(address(of: &ipcWrong), 1) }
        i += 1
    }
    bump(address(of: &ipcClientsDone))
}

func ipcServer(_ unused: UInt64) {
    let buf = callBuffer()
    defer { freeBuffer(buf) }
    while true {
        let r = sys(Call.ipcRecv, ipcEndpoint, buf, 8, 0)
        if r.status != 0 { _ = ath_add32(address(of: &ipcWrong), 1); break }
        if r.r2 == stopTag { _ = sys(Call.ipcReply, r.r1, buf, 0, 0); break }
        store64(buf, load64(buf) ^ 0x5555)
        if sys(Call.ipcReply, r.r1, buf, 1, r.r2 + 0x100).status != 0 { _ = ath_add32(address(of: &ipcWrong), 1) }
        _ = ath_add32(address(of: &ipcServed), 1)
    }
    bump(address(of: &ipcServersDone))
}

func ipc() {
    let ep = sys(Call.endpointCreate)
    check(ep.status == 0, "an endpoint")
    guard ep.status == 0 else { return }
    ipcEndpoint = ep.r1
    var made: [UInt64] = []
    var k = 0
    while k < ipcServers { made.append(start(ipcServer, 0)); k += 1 }
    k = 0
    while k < threads { made.append(start(ipcClient, UInt64(k))); k += 1 }
    waitAtLeast(address(of: &ipcClientsDone), threads)
    let buf = callBuffer()
    defer { freeBuffer(buf) }
    k = 0
    while k < ipcServers { _ = sys(Call.ipcCall, ipcEndpoint, buf, 0, stopTag, 8); k += 1 }
    waitAtLeast(address(of: &ipcServersDone), ipcServers)
    for t in made { join(t) }
    check(ath_load32(address(of: &ipcWrong)) == 0, "every call came back with its own reply", got: UInt64(ath_load32(address(of: &ipcWrong))))
    check(UInt64(ath_load32(address(of: &ipcServed))) == ipcRounds * UInt64(threads), "every call was served once", got: UInt64(ath_load32(address(of: &ipcServed))))
    _ = sys(Call.capClose, ep.r1)
}

// MARK: signal

let rounds: UInt64 = 500
nonisolated(unsafe) var sigA: UInt64 = 0
nonisolated(unsafe) var sigB: UInt64 = 0
nonisolated(unsafe) var sigWrong: UInt32 = 0
nonisolated(unsafe) var sigRounds: UInt32 = 0
nonisolated(unsafe) var sigDone: UInt32 = 0

func signalPing(_ unused: UInt64) {
    var i: UInt64 = 0
    while i < rounds {
        if sys(Call.signalRaise, sigA, 1).status != 0 { _ = ath_add32(address(of: &sigWrong), 1) }
        let w = sys(Call.signalWait, sigB, 1, 0)
        if w.status != 0 || w.r1 & 1 == 0 { _ = ath_add32(address(of: &sigWrong), 1) } else { _ = ath_add32(address(of: &sigRounds), 1) }
        i += 1
    }
    bump(address(of: &sigDone))
}

func signalPong(_ unused: UInt64) {
    var i: UInt64 = 0
    while i < rounds {
        let w = sys(Call.signalWait, sigA, 1, 0)
        if w.status != 0 || w.r1 & 1 == 0 { _ = ath_add32(address(of: &sigWrong), 1) }
        if sys(Call.signalRaise, sigB, 1).status != 0 { _ = ath_add32(address(of: &sigWrong), 1) }
        i += 1
    }
    bump(address(of: &sigDone))
}

func signals() {
    let a = sys(Call.signalCreate), b = sys(Call.signalCreate)
    check(a.status == 0 && b.status == 0, "two signals")
    guard a.status == 0, b.status == 0 else { return }
    sigA = a.r1; sigB = b.r1
    let t1 = start(signalPing, 0), t2 = start(signalPong, 0)
    waitAtLeast(address(of: &sigDone), 2)
    join(t1); join(t2)
    check(ath_load32(address(of: &sigWrong)) == 0, "every raise and wait of the ping-pong worked", got: UInt64(ath_load32(address(of: &sigWrong))))
    check(UInt64(ath_load32(address(of: &sigRounds))) == rounds, "the bit went back and forth every round", got: UInt64(ath_load32(address(of: &sigRounds))))
    _ = sys(Call.capClose, a.r1); _ = sys(Call.capClose, b.r1)
}

// MARK: addr_wait

nonisolated(unsafe) var turn: UInt32 = 0
nonisolated(unsafe) var handed: UInt64 = 0                // plain: only the turn's holder writes it
nonisolated(unsafe) var addrWrong: UInt32 = 0
nonisolated(unsafe) var addrDone: UInt32 = 0

func addrSide(_ me: UInt64) {
    let word = address(of: &turn)
    var i: UInt64 = 0
    while i < rounds {
        while true {
            let v = ath_load32(word)
            if UInt64(v) == me { break }
            let r = sys(Call.addrWait, word, UInt64(v), 0, 0)
            if r.status != 0 && r.status != 4 { _ = ath_add32(address(of: &addrWrong), 1) }   // ok, or would_block when the turn came already
        }
        handed &+= 1
        _ = ath_xchg32(word, UInt32(1 - me))
        _ = sys(Call.addrWake, word, 1)
        i += 1
    }
    bump(address(of: &addrDone))
}

func addrPingPong() {
    let t1 = start(addrSide, 0), t2 = start(addrSide, 1)
    waitAtLeast(address(of: &addrDone), 2)
    join(t1); join(t2)
    check(ath_load32(address(of: &addrWrong)) == 0, "addr_wait slept or saw the turn had come", got: UInt64(ath_load32(address(of: &addrWrong))))
    check(handed == 2 * rounds, "the turn's holder saw every count before it", got: handed)
}

// MARK: lock

let lockRounds: UInt64 = 2000
nonisolated(unsafe) var lockWord: UInt32 = 0
nonisolated(unsafe) var locked: UInt64 = 0                // plain: written only under the lock
nonisolated(unsafe) var lockDone: UInt32 = 0

func lockAdder(_ unused: UInt64) {
    var i: UInt64 = 0
    while i < lockRounds {
        Sys.lock(address(of: &lockWord))
        locked &+= 1
        Sys.unlock(address(of: &lockWord))
        i += 1
    }
    bump(address(of: &lockDone))
}

func lockCount() {
    var made: [UInt64] = []
    var k = 0
    while k < threads { made.append(start(lockAdder, 0)); k += 1 }
    waitAtLeast(address(of: &lockDone), threads)
    for t in made { join(t) }
    check(locked == lockRounds * UInt64(threads), "no add under the lock was lost", got: locked)
}

// MARK: kill a domain whose threads run

let killRounds = 3
let childSpinners: UInt64 = 3

func killSpinning(_ bootfs: Bootfs) {
    var round = 0
    while round < killRounds {
        round += 1
        let mem = sys(Call.memCreate, 1, 1)
        let here = sys(Call.vmMap, Process.own, mem.r1, 0, pageBytes, 0, rw)
        check(mem.status == 0 && here.status == 0, "a page to share with the child")
        guard mem.status == 0, here.status == 0 else { return }
        guard let child = try? Spawn.load(bootfs, "athanor/smpstress", me: Process.own, sched: Process.sched, authority: 0) else {
            check(false, "the child is loaded"); return
        }
        var block = StartupBuilder()
        block.args = ["smpstress", "spin"]
        guard let given = try? child.give(mem.r1, rights: Rights.mapRead.bits | Rights.mapWrite.bits) else { check(false, "the page is given"); return }
        block.add(HandleType.user0, raw: given)
        check((try? child.start(block)) != nil, "the child starts")
        // Until every spinner has counted and the first thread has made a thread: then they run, on whichever cores they were put.
        while true {
            var all = mmioRead64(here.r1) != 0, k: UInt64 = 1
            while k <= childSpinners { if mmioRead64(here.r1 + k * 8) == 0 { all = false }; k += 1 }
            if all { break }
            yieldSlice()
        }
        check(sys(Call.domainKill, child.domain, 0x5a).status == 0, "domain_kill of a running domain")
        check(child.exitCode() == 0x5a, "the killed domain ended with the code it was given")
        let info = sys(Call.domainInfo, child.domain)
        check(info.status == 0 && info.r1 == 2 && info.r3 == 0, "the killed domain has no thread left", got: info.r3)
        var before: [UInt64] = [], k: UInt64 = 0
        while k <= childSpinners { before.append(mmioRead64(here.r1 + k * 8)); k += 1 }
        yieldSlice()
        var same = true
        k = 0
        while k <= childSpinners { if mmioRead64(here.r1 + k * 8) != before[Int(k)] { same = false }; k += 1 }
        check(same, "nothing of the killed domain counts on")
        _ = sys(Call.capClose, child.domain)
        _ = sys(Call.vmUnmap, Process.own, here.r1, pageBytes)
        _ = sys(Call.capClose, mem.r1)
    }
}

nonisolated(unsafe) var shared: UInt64 = 0

func childSpinner(_ slot: UInt64) {
    let at = shared + slot * 8
    while true { mmioWrite64(at, mmioRead64(at) &+ 1) }                       // volatile, so the loop is not "no side effects"
}
func childBrief(_ unused: UInt64) {}

/// `smpstress spin`: spinners, and a first thread that makes threads that end at once, until its domain is killed.
func childSpin(_ s: Startup) -> Never {
    guard let h = s.take(HandleType.user0) else { Process.exit(code: 0xb001) }
    let at = sys(Call.vmMap, Process.own, h.raw, 0, pageBytes, 0, rw)
    if at.status != 0 { Process.exit(code: 0xb002) }
    _ = h.release()
    shared = at.r1
    var k: UInt64 = 1
    while k <= childSpinners { if startThread(childSpinner, k) == 0 { Process.exit(code: 0xb003) }; k += 1 }
    var made: UInt64 = 0
    while made < 4096 {
        let t = startThread(childBrief, 0, pages: 2)
        if t == 0 { break }
        _ = sys(Call.capClose, t)
        made += 1
        mmioWrite64(shared, made)
    }
    if made == 0 { mmioWrite64(shared, 1) }
    let own = shared + 0x80                                                     // a word of its own past the counted ones
    while true { mmioWrite64(own, mmioRead64(own) &+ 1) }
}

// MARK: memory taken from under threads that touch it

let regionPages: UInt64 = 8
enum Scenario { static let none: UInt64 = 0, unmap: UInt64 = 1, protect: UInt64 = 2, shrink: UInt64 = 3 }
nonisolated(unsafe) var scenario: UInt64 = 0
nonisolated(unsafe) var region: UInt64 = 0
nonisolated(unsafe) var touchedOnce: UInt32 = 0
nonisolated(unsafe) var faultsSeen: UInt32 = 0
nonisolated(unsafe) var recovered: UInt32 = 0
nonisolated(unsafe) var readersDone: UInt32 = 0
nonisolated(unsafe) var stopReading: UInt32 = 0
nonisolated(unsafe) var readBad: UInt32 = 0
nonisolated(unsafe) var faultEndpoint: UInt64 = 0
nonisolated(unsafe) var faultServerDone: UInt32 = 0

func mark(_ slot: UInt64) -> UInt64 { 0xa000 + slot }

/// Writes its mark into its word of every page, over and over, until a fault takes it elsewhere.
func toucher(_ slot: UInt64) {
    let base = region
    var first = true
    while true {
        var p: UInt64 = 0
        while p < regionPages { mmioWrite64(base + p * pageBytes + slot * 8, mark(slot)); p += 1 }
        if first { first = false; bump(address(of: &touchedOnce)) }
    }
}

/// Where an unmapped toucher is resumed: it says so and ends.
func recoverGone(_ faulted: UInt64) {
    bump(address(of: &recovered))
    _ = sys(Call.threadExit, 0)
    while true {}
}

/// Where a toucher whose pages became read only is resumed: it reads its word of every page until told to stop; each holds its mark.
func recoverReading(_ faulted: UInt64) {
    let slot = (faulted & (pageBytes - 1)) >> 3, base = region
    bump(address(of: &recovered))
    while ath_load32(address(of: &stopReading)) == 0 {
        var p: UInt64 = 0
        while p < regionPages { if mmioRead64(base + p * pageBytes + slot * 8) != mark(slot) { _ = ath_add32(address(of: &readBad), 1) }; p += 1 }
    }
    bump(address(of: &readersDone))
    _ = sys(Call.threadExit, 0)
    while true {}
}

func codeAddress(_ f: @convention(c) (UInt64) -> Void) -> UInt64 { UInt64(unsafe unsafeBitCast(f, to: UInt.self)) }

/// A stack pointer below the faulting one for a resumed function: aligned as at a function's entry.
func resumeStack(_ sp: UInt64) -> UInt64 {
#if arch(x86_64)
    return ((sp - 1024) & ~15) - 8
#else
    return (sp - 1024) & ~15
#endif
}

/// This domain's fault endpoint: the faults the scenario expects (in the region, of the kind it makes) are answered; anything else ends the
/// domain with 0xfa00 and the kind. A call from this program's first thread ends the server.
func faultServer(_ unused: UInt64) {
    let buf = callBuffer()
    defer { freeBuffer(buf) }
    while true {
        let r = sys(Call.ipcRecv, faultEndpoint, buf, 8, 0)
        if r.status != 0 { break }
        if r.r3 >> 63 == 0 { _ = sys(Call.ipcReply, r.r1, buf, 0, 0); break }
        let kind = load64(buf + 8), at = load64(buf + 16), sp = load64(buf + 32), which = scenario
        let inRegion = at >= region && at < region + regionPages * pageBytes
        if which == Scenario.none || !inRegion || kind != which {
            Log.write("athanor: smpstress: an unexpected fault, kind " + String(kind) + "\n")
            store64(buf, 0xfa00 | kind)
            _ = sys(Call.ipcReply, r.r1, buf, 1, 3)              // end the domain
            continue
        }
        if which == Scenario.shrink {
            _ = sys(Call.ipcReply, r.r1, buf, 0, 2)              // end the thread
        } else {
            if which == Scenario.unmap { store64(buf, codeAddress(recoverGone)) } else { store64(buf, codeAddress(recoverReading)) }
            store64(buf + 8, resumeStack(sp))
            store64(buf + 16, at)
            _ = sys(Call.ipcReply, r.r1, buf, 3, 1)              // resume at pc, sp, first argument
        }
        bump(address(of: &faultsSeen))
    }
    bump(address(of: &faultServerDone))
}

func takenFromUnder(_ which: UInt64) {
    for w in [address(of: &touchedOnce), address(of: &faultsSeen), address(of: &recovered), address(of: &readersDone), address(of: &stopReading), address(of: &readBad)] { reset(w) }
    let m = which == Scenario.shrink ? sys(Call.memCreate, regionPages, 4, regionPages, 0) : sys(Call.memCreate, regionPages, 0)
    let at = m.status == 0 ? sys(Call.vmMap, Process.own, m.r1, 0, regionPages * pageBytes, 0, rw) : m
    check(m.status == 0 && at.status == 0, "eight pages to touch")
    guard m.status == 0, at.status == 0 else { return }
    region = at.r1
    scenario = which
    var made: [UInt64] = []
    var k = 0
    while k < threads { made.append(start(toucher, UInt64(k))); k += 1 }
    waitAtLeast(address(of: &touchedOnce), threads)
    switch which {
    case Scenario.unmap: check(sys(Call.vmUnmap, Process.own, region, regionPages * pageBytes).status == 0, "unmapped under the touching threads")
    case Scenario.protect: check(sys(Call.vmProtect, Process.own, region, regionPages * pageBytes, Prot.read).status == 0, "made read only under the touching threads")
    default:
        let r = sys(Call.mem, 0, m.r1, 2)
        check(r.status == 0 && r.r1 == regionPages, "shrunk to two pages under the touching threads", got: r.status)
    }
    waitAtLeast(address(of: &faultsSeen), threads)
    if which != Scenario.shrink { waitAtLeast(address(of: &recovered), threads) }
    if which == Scenario.protect {
        _ = ath_xchg32(address(of: &stopReading), 1)
        waitAtLeast(address(of: &readersDone), threads)
        check(ath_load32(address(of: &readBad)) == 0, "the read-only pages hold what each thread wrote", got: UInt64(ath_load32(address(of: &readBad))))
    }
    for t in made { join(t) }
    check(Int(ath_load32(address(of: &faultsSeen))) == threads, "each touching thread faulted once", got: UInt64(ath_load32(address(of: &faultsSeen))))
    scenario = Scenario.none
    if which != Scenario.unmap { _ = sys(Call.vmUnmap, Process.own, region, regionPages * pageBytes) }
    if which == Scenario.shrink {
        let i = sys(Call.capInfo, m.r1)
        check(i.status == 0 && i.r3 & 0x0fff_ffff_ffff_ffff == 2, "the memory is two pages", got: i.r3)
    }
    _ = sys(Call.capClose, m.r1)
}

// MARK: entry

func run(_ s: Startup) -> UInt64 {
    let ep = sys(Call.endpointCreate)
    check(ep.status == 0, "a fault endpoint")
    guard ep.status == 0 else { return 1 }
    faultEndpoint = ep.r1
    let server = start(faultServer, 0)
    check(sys(Call.faultBind, Process.own, ep.r1).status == 0, "faults bound to this program's endpoint")
    ipc(); signals(); addrPingPong(); lockCount()
    if let b = s.take(HandleType.bootfs), let bootfs = try? Bootfs.map(b.raw, me: Process.own) {
        _ = b.release()
        killSpinning(bootfs)
    } else {
        check(false, "the bootfs image is mapped")
    }
    takenFromUnder(Scenario.unmap); takenFromUnder(Scenario.protect); takenFromUnder(Scenario.shrink)
    let buf = callBuffer()
    defer { freeBuffer(buf) }
    _ = sys(Call.ipcCall, faultEndpoint, buf, 0, 1, 8)
    waitAtLeast(address(of: &faultServerDone), 1)
    join(server)
    Log.write("athanor: smpstress: " + String(passed) + " of " + String(total) + (passed == total ? " checks passed\n" : " checks FAILED\n"))
    return passed == total ? 0 : 1
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    guard let started = try? Startup.run(at: startup) else { log("athanor: smpstress: bad start\n"); Process.exit(code: 0xb000) }
    if started.args.count == 2, Array(started.args[1].utf8) == Array("spin".utf8) { childSpin(started) }
    Process.exit(code: run(started))
}
