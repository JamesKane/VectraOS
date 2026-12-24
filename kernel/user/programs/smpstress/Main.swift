// [BM] smpstress: the calls that cross between threads, run by several threads at once, so that on a machine with more than one core they run on
// different cores at the same moment. Every result is a count held against what it must be, and every wait is unbounded (the boot's limit is the
// only bound) but the code check's, which gives up on a thread that never comes back: nothing here is timed. The same checks hold on one core, where they test the same rules without the parallelism.
//   ipc     two servers and four clients on one endpoint: every reply is the one its call asked for
//   signal  two threads hand a bit back and forth through two Signals
//   addr    two threads hand a turn back and forth through addr_wait and addr_wake; a plain count kept by the turn's holder is never lost
//   lock    four threads add to a plain count under the floor's futex lock
//   kill    a child domain whose threads spin, and whose first thread makes and ends threads, is killed: it ends with the code, no thread left
//   domains, threads
//           more domains, and more threads of this program, than the kernel has slots or address-space ids for, one after another: each domain
//           checks what its own memory holds (Child.S). The kernel has room for as many domains, threads and Memories after them as before
//   wait    all the threads the kernel has room for wait at once on one endpoint, one signal, one address and one deadline: each is served, woken
//           or told of the end, once
//   unmap, protect, shrink
//           four threads touch eight pages while another unmaps them, makes them read only, or shrinks their Memory to two pages: each thread
//           faults once, on this program's own fault endpoint, and is resumed elsewhere (unmap: it ends; protect: it reads the pages on, and
//           finds what it wrote) or ended by the fault's verdict (shrink)
//   code    as many threads as cores run the same functions, which are written again round after round: each run returns what was written last.
//           The pages are made writable and executable in turn, or written through a second mapping, or are new memory over frames that held the
//           round's before. An instruction cache that kept an old line shows as an old answer (on hardware: QEMU models no stale one)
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

// MARK: domains and threads, one after another

@_extern(c, "smp_child_copy") func smpChildCopy(_ to: UInt64) -> UInt64

/// Each a slot, an address-space id and frames that an earlier one had: with those `room` makes before and after, more than there are of any.
let manyDomains: UInt64 = 2200
/// How many are there at a time, started and not yet looked at: they run on other cores, and end while the next are made.
let domainsAtOnce = 4
let childCode: UInt64 = 0x20_0001_0000, childData: UInt64 = 0x21_0000_0000

struct Numbered { var domain: UInt64, number: UInt64, pages: UInt64, memory: UInt64, view: UInt64 }

/// Starts domain `n`: the code page mapped, memory of its own that says whose it is, one thread. The frames of ended ones come back in another
/// order than they went, and the page count varies, so a translation left over from an earlier domain shows another page than it should.
/// `more` is done with the domain before its thread starts.
func startNumbered(_ n: UInt64, code: UInt64, more: (UInt64) -> Bool = { _ in true }) -> Numbered? {
    let pages = 5 + n % 4, d = sys(Call.domainCreate, 0), m = sys(Call.memCreate, pages, 1)
    guard d.status == 0, m.status == 0 else { check(false, "a domain and its memory are made", got: n); return nil }
    let view = sys(Call.vmMap, Process.own, m.r1, 0, pages * pageBytes, 0, rw)
    let own = sys(Call.capCopy, d.r1, Rights.kill.bits, d.r1)
    guard view.status == 0, own.status == 0 else { check(false, "its memory and its handle are given", got: n); return nil }
    var p: UInt64 = 0
    while p < pages { store64(view.r1 + p * pageBytes, n * 256 + p); p += 1 }
    store64(view.r1 + 8, own.r1)
    guard sys(Call.vmMap, d.r1, code, 0, pageBytes, childCode, Prot.read | Prot.exec).status == 0,
          sys(Call.vmMap, d.r1, m.r1, 0, pages * pageBytes, childData, rw).status == 0, more(d.r1) else { check(false, "its memory is mapped", got: n); return nil }
    let t = sys(Call.threadCreate, d.r1, Process.sched, childCode, childData, n | pages << 32, 0)
    guard t.status == 0, sys(Call.threadStart, t.r1).status == 0 else { check(false, "its thread starts", got: n); return nil }
    _ = sys(Call.capClose, t.r1)
    return Numbered(domain: d.r1, number: n, pages: pages, memory: m.r1, view: view.r1)
}

/// Waits for a domain's end, looks at what it said and left, and closes everything of it. Whether all was right.
func endNumbered(_ c: Numbered) -> Bool {
    let code = Spawned(domain: c.domain, entry: 0, me: 0, sched: 0, stackTop: 0).exitCode()
    var right = code == 0x5a00_0000 + c.number, p: UInt64 = 0
    while p < c.pages {
        let at = c.view + p * pageBytes, is0 = c.number * 256 + p
        if mmioRead64(at) != is0 || mmioRead64(at + 16) != ~is0 { right = false }
        p += 1
    }
    if !right { Log.write("athanor: smpstress: domain " + String(c.number) + " ended with " + String(code) + "\n") }
    _ = sys(Call.vmUnmap, Process.own, c.view, c.pages * pageBytes)
    _ = sys(Call.capClose, c.memory)
    _ = sys(Call.capClose, c.domain)
    return right
}

let bigPages: UInt64 = 4096, bigRounds: UInt64 = 40
nonisolated(unsafe) var callWords: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)

/// A domain that is dead has given back what it had. Each is the only holder of 16 MiB and of the receiving end of an endpoint. It is asked for its
/// state over and over, and the moment it reads as dead one of the two is looked at, in turns: every frame of the memory is free, against a count
/// taken before its thread started (the kernel counts them again when a domain is made, and nothing else runs beside smpstress), or a call to the
/// endpoint finds nobody who could answer (with a deadline that is past, so that it never waits for the end to come).
func givenBack(_ code: UInt64) {
    func free() -> UInt64 {
        let d = sys(Call.domainCreate, 0)
        let n = ath_load64(supportPage + ATH_SUPPORT_FRAMES_FREE * 8)
        _ = sys(Call.domainKill, d.r1, 0); _ = sys(Call.capClose, d.r1)
        return n
    }
    var n: UInt64 = 0, memory: UInt64 = 0, handles: UInt64 = 0, there: UInt64 = 0
    while n < bigRounds {
        let ep = sys(Call.endpointCreate), badge = sys(Call.badgeMint, ep.r1, 1)
        guard ep.status == 0, badge.status == 0 else { break }
        let c = startNumbered(n, code: code) { d in
            let big = sys(Call.memCreate, bigPages, 1)
            let mapped = sys(Call.vmMap, d, big.r1, 0, bigPages * pageBytes, childData + (1 << 30), rw), given = sys(Call.capCopy, ep.r1, Rights.reply.bits, d)
            _ = sys(Call.capClose, big.r1); _ = sys(Call.capClose, ep.r1)
            there = free()                                                      // before its thread starts: it may be dead soon after
            return big.status == 0 && mapped.status == 0 && given.status == 0
        }
        guard let c else { break }
        while true {
            let info = sys(Call.domainInfo, c.domain)
            if info.status != 0 || info.r1 == 2 { break }
            yieldSlice()
        }
        if n & 1 == 0 {
            if free() >= there + bigPages { memory += 1 }
        } else if sys(Call.ipcCall, badge.r1, address(of: &callWords), 1, 0, 1, 1).status == UInt64(Status.revoked.rawValue) { handles += 1 }
        _ = endNumbered(c)
        _ = sys(Call.capClose, badge.r1)
        n += 1
    }
    check(memory == bigRounds / 2, "the memory of a domain that reads as dead is free", got: memory)
    check(handles == bigRounds / 2, "the handles of a domain that reads as dead are closed", got: handles)
}

func manyInTurn() {
    let code = sys(Call.memCreate, 1, 3)
    let at = sys(Call.vmMap, Process.own, code.r1, 0, pageBytes, 0, rw)
    check(code.status == 0 && at.status == 0, "a page for the domains' code")
    guard code.status == 0, at.status == 0 else { return }
    _ = smpChildCopy(at.r1)
    _ = sys(Call.vmUnmap, Process.own, at.r1, pageBytes)
    var live: [Numbered] = [], right: UInt64 = 0, n: UInt64 = 0
    while n < manyDomains {
        guard let c = startNumbered(n, code: code.r1) else { break }
        live.append(c)
        if live.count == domainsAtOnce { if endNumbered(live.removeFirst()) { right += 1 } }
        n += 1
    }
    for c in live { if endNumbered(c) { right += 1 } }
    check(right == manyDomains, "each of many domains found its own memory", got: right)
    givenBack(code.r1)
    _ = sys(Call.capClose, code.r1)
    var made: UInt64 = 0
    while made < manyDomains {
        let t = startThread(childBrief, 0, pages: 2)
        if t == 0 { break }
        join(t)
        made += 1
    }
    check(made == manyDomains, "many threads started and ended", got: made)
}

/// How many more domains, threads and Memories the kernel takes now: each is made until it is refused, by the kernel's room for its kind or by this
/// program's 15,456 handles, whichever is less, and then they are ended. The same numbers
/// before and after others came and went say that those left nothing behind.
func room() -> (domains: UInt64, threads: UInt64, memories: UInt64) {
    func fill(_ make: () -> (status: UInt64, handle: UInt64), _ what: StaticString) -> [UInt64] {
        var made: [UInt64] = [], last: UInt64 = 0
        while made.count < 16_000 {                                                 // past the 15,456 handles this program may hold
            let r = make()
            if r.status != 0 { last = r.status; break }
            made.append(r.handle)
        }
        check(last == UInt64(Status.noMemory.rawValue), what, got: last)
        return made
    }
    func end(_ d: UInt64) { _ = sys(Call.domainKill, d, 0); _ = sys(Call.capClose, d) }
    let domains = fill({ let r = sys(Call.domainCreate, 0); return (r.status, r.r1) }, "a domain too many is refused with no memory")
    for d in domains { end(d) }
    let home = sys(Call.domainCreate, 0)                                            // never started, they end with this
    check(home.status == 0, "a domain is made after those ended", got: home.status)
    let threads = fill({ let r = sys(Call.threadCreate, home.r1, Process.sched, childCode, childData, 0, 0); return (r.status, r.r1) },
                       "a thread too many is refused with no memory")
    for t in threads { _ = sys(Call.capClose, t) }
    end(home.r1)
    let memories = fill({ let r = sys(Call.memCreate, 1, 0); return (r.status, r.r1) }, "a Memory too many is refused with no memory")
    for m in memories { _ = sys(Call.capClose, m) }
    return (UInt64(domains.count), UInt64(threads.count), UInt64(memories.count))
}

// MARK: many threads waiting on one object

@_extern(c, "smp_waiter") func smpWaiter()
/// What the waiting threads read and count in (Child.S), page aligned.
nonisolated(unsafe) var waitBlock: UInt64 = 0
nonisolated(unsafe) var manyWaiters = 1000

/// Threads that each make `call` once, all asleep in it when this returns; the count of them, and their handles. `want` is what the call is to answer.
func waitTogether(_ call: UInt64, _ args: [UInt64], want: Status) -> [UInt64] {
    store64(waitBlock, call)
    var k: UInt64 = 1
    for a in args { store64(waitBlock + k * 8, a); k += 1 }
    while k < 7 { store64(waitBlock + k * 8, 0); k += 1 }
    store64(waitBlock + 56, UInt64(want.rawValue)); store64(waitBlock + 64, 0); store64(waitBlock + 72, 0)
    let entry = UInt64(unsafe unsafeBitCast(smpWaiter as @convention(c) () -> Void, to: UInt.self))
    var made: [UInt64] = []
    while made.count < manyWaiters {
        let t = sys(Call.threadCreate, Process.own, Process.sched, entry, waitBlock, 0, 0)
        if t.status != 0 { break }
        made.append(t.r1)
        if sys(Call.threadStart, t.r1).status != 0 { break }
    }
    for t in made { while sys(Call.threadInfo, t).r1 < 3 { yieldSlice() } }                              // blocked, or ended with a wrong answer
    return made
}

/// `room`: the threads the kernel had room for. Some are left for the programs beside this one.
func manyWait(_ room: UInt64) {
    manyWaiters = Int(room) - 64
    let m = sys(Call.memCreate, 1, 0), at = sys(Call.vmMap, Process.own, m.r1, 0, pageBytes, 0, rw)
    check(at.status == 0, "a page for the waiting threads")
    guard at.status == 0 else { return }
    waitBlock = at.r1
    let buf = callBuffer()
    defer { freeBuffer(buf) }
    let word = waitBlock + 2048
    func ended(_ made: [UInt64]) -> (as: UInt64, otherwise: UInt64) { for t in made { join(t) }; return (load64(waitBlock + 64), load64(waitBlock + 72)) }
    // Answered: every one is in the queue before the first is taken.
    let ep = sys(Call.endpointCreate).r1
    var made = waitTogether(Call.ipcCall, [ep, buf, 0, 7, 0], want: .ok), served = 0
    check(made.count == manyWaiters, "many threads call one endpoint", got: UInt64(made.count))
    while true {
        let r = sys(Call.ipcRecv, ep, buf, 8, 1)                                                    // a poll: it stops when the queue is empty
        if r.status != 0 { break }
        if r.r2 == 7, sys(Call.ipcReply, r.r1, buf, 0, 0).status == 0 { served += 1 }
    }
    let all = UInt64(made.count)
    var got = ended(made)
    check(served == made.count && got.as == all, "every queued call is served", got: got.as)
    // The endpoint ends under them.
    made = waitTogether(Call.ipcCall, [ep, buf, 0, 7, 0], want: .revoked)
    _ = sys(Call.capClose, ep)
    got = ended(made)
    check(got.as == all, "every queued call is told that the endpoint ended", got: got.as)
    // One signal: a bit nobody wants wakes nobody, each raise of the one they want wakes one, and the end tells the rest.
    let signal = sys(Call.signalCreate).r1
    made = waitTogether(Call.signalWait, [signal, 2, 0], want: .ok)
    var k = 0
    while k < 200 { _ = sys(Call.signalRaise, signal, 1); _ = sys(Call.signalRaise, signal, 2); k += 1 }
    _ = sys(Call.capClose, signal)
    got = ended(made)
    check(got.as == 200 && got.otherwise == all - 200, "200 raises wake 200 of many waiters", got: got.as)
    // One address: as many as asked for, then all the others.
    made = waitTogether(Call.addrWait, [word, 0, 0, 0], want: .ok)
    let some = sys(Call.addrWake, word, 100).r1, rest = sys(Call.addrWake, word, ~0).r1
    got = ended(made)
    check(some == 100 && some + rest == all && got.as == all, "a wake takes as many as it asks for, or all", got: some + rest)
    // One deadline for all of them.
    made = waitTogether(Call.addrWait, [word, 0, UInt64(Clock.monotonic()) + 500_000_000, 0], want: .timedOut)
    got = ended(made)
    check(got.as == all, "every one of many waits times out", got: got.as)
    Log.write("athanor: smpstress: " + String(all) + " threads waited together on one endpoint, signal, address and deadline\n")
    _ = sys(Call.vmUnmap, Process.own, waitBlock, pageBytes); _ = sys(Call.capClose, m.r1)
}

func oneAfterAnother() -> UInt64 {
    let before = room()
    check(before.domains >= 240, "at least 240 domains at once", got: before.domains)       // 255 with 8-bit ids, else as many as handles, less those there
    manyInTurn()
    // An ended domain says so before its reap is done, and holds its slot until then: one that another core is still finishing (this program's last
    // child, or one from before it) is counted again. One that never goes is still missing at the last look.
    var after = room(), looks = 1
    func enough() -> Bool { after.domains >= before.domains && after.threads >= before.threads && after.memories >= before.memories }
    while !enough(), looks < 5 { after = room(); looks += 1 }
    func text(_ r: (domains: UInt64, threads: UInt64, memories: UInt64)) -> String {
        String(r.domains) + " domains, " + String(r.threads) + " threads, " + String(r.memories) + " memories"
    }
    check(enough(), "the kernel has room for as much as before")
    Log.write("athanor: smpstress: room for " + text(before) + "; after " + String(manyDomains) + " domains and threads, " + text(after) + "\n")
    return after.threads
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

// MARK: code written again

/// The barrier a thread needs before it runs instructions that were written while it ran (Child.S).
@_extern(c, "smp_code_barrier") func smpCodeBarrier()

let codePages: UInt64 = 2, codeSlot: UInt64 = 128           // two pages of small functions, two cache lines apart
let codeSlots = codePages * pageBytes / codeSlot
let codeRounds: UInt64 = 200
nonisolated(unsafe) var codeAt: UInt64 = 0                  // where the round's functions are, and the number each returns with its own
nonisolated(unsafe) var codeStamp: UInt64 = 0
nonisolated(unsafe) var codeGo: UInt32 = 0                  // the round the threads may run; the two counts are of the threads that came to it, and that ran it
nonisolated(unsafe) var codeHere: UInt32 = 0
nonisolated(unsafe) var codeRan: UInt32 = 0
nonisolated(unsafe) var codeStop: UInt32 = 0
nonisolated(unsafe) var codeStale: UInt32 = 0

/// Writes the functions at `to`: number `k` returns `stamp << 8 | k`, in few enough bytes to lie in one cache line.
func writeCode(_ to: UInt64, _ stamp: UInt64) {
    var k: UInt64 = 0
    while k < codeSlots {
        let v = stamp << 8 | k, at = to + k * codeSlot
#if arch(arm64)
        store64(at, (0x5280_0000 | (v & 0xffff) << 5) | (0x72a0_0000 | (v >> 16) << 5) << 32)   // mov w0, low half; movk w0, high half, lsl 16
        store64(at + 8, 0xd65f_03c0)                                                            // ret
#else
        store64(at, 0xb8 | v << 8 | 0xc3 << 40)                                                 // mov eax, v; ret
#endif
        k += 1
    }
}

/// How long a thread spins for the others before the check is given up (nanoseconds): a round takes far less anywhere it works at all.
let codePatience: UInt64 = 60_000_000_000
nonisolated(unsafe) var codeLost: UInt32 = 0

/// Spins, so that the thread keeps its core, until the count is at least `n`. With fewer cores than threads each gives way after a while. Old
/// instructions may send a thread anywhere, and one that never comes back must not leave the rest spinning: past `codePatience` the first to
/// give up says so and ends the program.
func spinAtLeast(_ word: UInt64, _ n: UInt32) {
    var tries = 0, until: UInt64 = 0
    while ath_load32(word) < n {
        tries += 1
        guard tries & 0x3fff == 0 else { continue }
        yieldSlice()
        let now = UInt64(Clock.monotonic())
        if until == 0 { until = now + codePatience }
        if now < until { continue }
        if ath_xchg32(address(of: &codeLost), 1) == 0 {
            check(false, "every thread comes back from the code it ran", got: codeStamp)
            Log.write("athanor: smpstress: " + String(passed) + " of " + String(total) + " checks FAILED\n")
            Process.exit(code: 0xb005)
        }
    }
}

/// Runs the round's functions once every thread has come to it, and counts the answers that are not what was written last.
func runCode(_ all: UInt32) {
    _ = ath_add32(address(of: &codeHere), 1)
    spinAtLeast(address(of: &codeHere), all)
    smpCodeBarrier()
    let at = codeAt, stamp = codeStamp
    var k: UInt64 = 0
    while k < codeSlots {
        let f = unsafe unsafeBitCast(UInt(at + k * codeSlot), to: (@convention(c) () -> UInt32).self)
        if UInt64(f()) != stamp << 8 | k { _ = ath_add32(address(of: &codeStale), 1) }
        k += 1
    }
    _ = ath_add32(address(of: &codeRan), 1)
}

func codeRunner(_ all: UInt64) {
    var round: UInt32 = 1
    while true {
        spinAtLeast(address(of: &codeGo), round)
        if ath_load32(address(of: &codeStop)) != 0 { return }
        runCode(UInt32(all))
        round += 1
    }
}

/// Whether every core the support page counts is running a thread now.
func everyCoreRuns(_ cores: UInt64) -> Bool {
    var c: UInt64 = 0
    while c < cores { if mmioRead64(supportPage + (ATH_SUPPORT_CORE_LOAD + c * 4 + 3) * 8) == 0 { return false }; c += 1 }
    return true
}

func codeAgain() {
    let cores = max(1, min(load64(supportPage + ATH_SUPPORT_CORES * 8), 16)), all = max(cores, 2)
    var made: [UInt64] = [], full: UInt64 = 0
    while UInt64(made.count) + 1 < all { let t = startThread(codeRunner, all); if t == 0 { break }; made.append(t) }
    check(UInt64(made.count) + 1 == all, "a thread for every core")
    guard UInt64(made.count) + 1 == all else { Process.exit(code: 0xb004) }       // those made spin for the rest
    /// One round on every core, of the functions at `at`: how many answers were old.
    func round(_ at: UInt64) -> UInt64 {
        codeAt = at
        reset(address(of: &codeHere)); reset(address(of: &codeRan)); reset(address(of: &codeStale))
        _ = ath_add32(address(of: &codeGo), 1)
        if everyCoreRuns(cores) { full += 1 }
        runCode(UInt32(all))
        spinAtLeast(address(of: &codeRan), UInt32(all))
        return UInt64(ath_load32(address(of: &codeStale)))
    }
    let length = codePages * pageBytes, rx = Prot.read | Prot.exec
    var stale: UInt64 = 0, refused: UInt64 = 0, n: UInt64 = 0
    func ok(_ status: UInt64) { if status != 0 { refused += 1 } }

    // One mapping, writable and executable in turn.
    let mem = sys(Call.memCreate, codePages, 3)
    let there = sys(Call.vmMap, Process.own, mem.r1, 0, length, 0, rw)
    check(mem.status == 0 && there.status == 0, "pages for code")
    if mem.status == 0, there.status == 0 {
        while n < codeRounds {
            codeStamp += 1
            if n > 0 { ok(sys(Call.vmProtect, Process.own, there.r1, length, rw).status) }
            writeCode(there.r1, codeStamp)
            ok(sys(Call.vmProtect, Process.own, there.r1, length, rx).status)
            if refused != 0 { break }
            stale += round(there.r1); n += 1
        }
        check(refused == 0 && n == codeRounds, "code is written and made executable in turn", got: n)
        check(stale == 0, "code written through its own mapping runs as written", got: stale)

        // A second mapping of the same memory stays writable; vm_protect gives the executable one the access it has.
        let second = sys(Call.vmMap, Process.own, mem.r1, 0, length, 0, rw)
        stale = 0; n = 0; ok(second.status)
        while refused == 0, n < codeRounds {
            codeStamp += 1
            writeCode(second.r1, codeStamp)
            ok(sys(Call.vmProtect, Process.own, there.r1, length, rx).status)
            if refused != 0 { break }
            stale += round(there.r1); n += 1
        }
        check(refused == 0 && n == codeRounds, "code is written through a second mapping", got: n)
        check(stale == 0, "code written through a second mapping runs as written", got: stale)
        ok(sys(Call.vmUnmap, Process.own, second.r1, length).status)
        ok(sys(Call.vmUnmap, Process.own, there.r1, length).status)
    }
    _ = sys(Call.capClose, mem.r1)

    // New memory each round, once the last round's is gone: the kernel gives the frames freed last first. Its pages are there when it is
    // mapped to run in the odd rounds, and in the even ones the first thread's touch of each maps it.
    stale = 0; n = 0; refused = 0
    while n < codeRounds {
        codeStamp += 1
        let m = sys(Call.memCreate, codePages, 2 | n & 1)
        let write = sys(Call.vmMap, Process.own, m.r1, 0, length, 0, rw)
        ok(m.status); ok(write.status)
        if refused != 0 { break }
        writeCode(write.r1, codeStamp)
        ok(sys(Call.vmUnmap, Process.own, write.r1, length).status)
        let run = sys(Call.vmMap, Process.own, m.r1, 0, length, 0, rx)
        ok(run.status)
        if refused != 0 { break }
        stale += round(run.r1); n += 1
        ok(sys(Call.vmUnmap, Process.own, run.r1, length).status)
        ok(sys(Call.capClose, m.r1).status)
    }
    check(refused == 0 && n == codeRounds, "code is written to new memory", got: n)
    check(stale == 0, "code in frames that held other code runs as written", got: stale)

    _ = ath_xchg32(address(of: &codeStop), 1)
    _ = ath_add32(address(of: &codeGo), 1)
    for t in made { join(t) }
    Log.write("athanor: smpstress: code written " + String(codeStamp) + " times ran on " + String(all) + " threads, every one of " + String(cores)
              + " cores running in " + String(full) + " rounds\n")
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
    manyWait(oneAfterAnother())
    takenFromUnder(Scenario.unmap); takenFromUnder(Scenario.protect); takenFromUnder(Scenario.shrink)
    codeAgain()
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
