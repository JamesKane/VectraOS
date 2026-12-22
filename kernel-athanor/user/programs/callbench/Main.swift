// [BM] callbench: what the kernel's calls cost, as `budget name=... value=... unit=ns` lines (docs/performance.md) with no limit: nothing here is
// judged. It is the first program of its own boot image, in userboot's place, so that nothing else runs beside it: no driver, no service, no disk.
//
// A thread cannot ask for a core, so the program arranges for one. As many threads as cores spin, one on each. Each times the same arithmetic, and
// the one on the fastest core measures while the others go on spinning. A thread woken then has no idle core to go to and runs on the measuring one
// (`same_core`); for the `other_core` figures the thread on the second fastest core sleeps, and the thread woken goes there, the only idle core.
//
// The server of the calls is this program again, in a domain of its own. The first program gets its Domain, the boot image and the log as three
// arguments; the server a startup block and nothing else, which is how the two are told apart.
import Sys

let pageBytes: UInt64 = 4096
let rw = Prot.read | Prot.write, rx = Prot.read | Prot.exec
let samples = 1001, warming = 200                   // the first are left out: caches, predictors and the page tables settle in them

nonisolated(unsafe) var domain: UInt64 = 0
nonisolated(unsafe) var image: UInt64 = 0

func fail(_ what: StaticString, _ got: UInt64 = 0) -> Never {
    Log.write("callbench: FAILED: "); log(what)
    Log.write(" (status " + String(got) + ")\n")
    restart()
}
func need(_ r: Reply, _ what: StaticString) -> UInt64 {
    if r.status != 0 { fail(what, r.status) }
    return r.r1
}

/// Asks firmware for a reset (the first program holds the hardware authority); ends the domain if it is refused.
func restart() -> Never {
    let root = sys(Call.lease, LeaseOp.root)
    if root.status == 0 {
        let trap = sys(Call.lease, 12, root.r1, 2)                 // op 12: a Trap for firmware's reset alone; op 13 calls it
        if trap.status == 0 { _ = sys(Call.lease, 13, trap.r1, 1) }
    }
    Process.exit(code: 1)
}

// MARK: figures

struct Figure { var name: String, median: UInt64, low: UInt64, high: UInt64, batch: UInt64 }
nonisolated(unsafe) var figures: [Figure] = []

/// Takes the samples of one figure. `body` does the thing `batch` times and returns the ticks it took.
func measure(_ name: String, batch: UInt64, _ body: () -> UInt64) {
    var taken: [UInt64] = []
    taken.reserveCapacity(samples)
    var i = 0
    while i < warming { _ = body(); i += 1 }
    i = 0
    while i < samples { taken.append(body()); i += 1 }
    taken.sort()
    let hz = Clock.hz
    func ns(_ ticks: UInt64) -> UInt64 { (ticks &* 1_000_000_000 / hz + batch / 2) / batch }
    figures.append(Figure(name: name, median: ns(taken[samples / 2]), low: ns(taken[samples / 10]), high: ns(taken[samples - 1 - samples / 10]), batch: batch))
}

/// The ticks `body` takes when done `n` times.
@inline(__always) func timed(_ n: UInt64, _ body: () -> Void) -> UInt64 {
    let from = ath_counter()
    var i: UInt64 = 0
    while i < n { body(); i += 1 }
    return ath_counter() &- from
}

// MARK: threads that hold the cores

nonisolated(unsafe) var holders: UInt64 = 0
nonisolated(unsafe) var arrived: UInt32 = 0, compared: UInt32 = 0
nonisolated(unsafe) var speeds: UInt64 = 0               // a page: each holder's ticks for the arithmetic
nonisolated(unsafe) var resting: UInt32 = 0              // 1: the second fastest core's holder sleeps
nonisolated(unsafe) var over: UInt32 = 0
nonisolated(unsafe) var chainEnd: UInt64 = 1

func spinAtLeast(_ word: UInt64, _ n: UInt64) { while UInt64(ath_load32(word)) < n {} }

/// The least time a chain of multiplications takes on this core, over enough of them for its clock to have risen.
func speed() -> UInt64 {
    var least = UInt64.max, r = 0, x = ath_load64(address(of: &chainEnd))
    while r < 400 {
        let from = ath_counter()
        var i = 0
        while i < 20_000 { x = x &* 0x5851_f42d_4c95_7f2d &+ 0x1405_7b7e_f767_814f; i += 1 }
        _ = ath_add64(address(of: &chainEnd), x)
        least = min(least, ath_counter() &- from)
        r += 1
    }
    return least
}

func holder(_ me: UInt64) {
    _ = ath_add32(address(of: &arrived), 1)
    spinAtLeast(address(of: &arrived), holders)
    store64(speeds + me * 8, speed())
    _ = ath_add32(address(of: &compared), 1)
    spinAtLeast(address(of: &compared), holders)
    var first: UInt64 = 0, second = UInt64.max, h: UInt64 = 1
    while h < holders { if load64(speeds + h * 8) < load64(speeds + first * 8) { first = h }; h += 1 }
    h = 0
    while h < holders { if h != first, second == UInt64.max || load64(speeds + h * 8) < load64(speeds + second * 8) { second = h }; h += 1 }
    if me == first {
        measureAll()
        Log.write("callbench: measured on the fastest of " + String(holders) + " cores (" + String(load64(speeds + first * 8)) + " ticks for the arithmetic"
                  + (second == UInt64.max ? ")\n" : "; the other core " + String(load64(speeds + second * 8)) + ")\n"))
        rest(false)
        _ = ath_xchg32(address(of: &over), 1)
        _ = sys(Call.addrWake, address(of: &over), 1)
        return
    }
    let word = address(of: &resting)
    while ath_load32(address(of: &over)) == 0 { if me == second, ath_load32(word) == 1 { _ = sys(Call.addrWait, word, 1, 0, 0) } }
}

/// How many cores the support page says run a thread now.
func running() -> UInt64 {
    var c: UInt64 = 0, n: UInt64 = 0
    while c < min(holders, 16) { n += ath_load64(supportPage + (ATH_SUPPORT_CORE_LOAD + c * 4 + 3) * 8) & 1; c += 1 }
    return n
}

/// Lets the second fastest core go idle, or has it held again, and waits until it is.
func rest(_ yes: Bool) {
    let word = address(of: &resting)
    _ = ath_xchg32(word, yes ? 1 : 0)
    if !yes { _ = sys(Call.addrWake, word, 1) }
    let want = min(holders, 16) - (yes ? 1 : 0)
    var tries = 0
    while holders <= 16, running() != want { tries += 1; if tries > 1 << 28 { fail("the cores are held", running()) } }
}

// MARK: calls between two domains

func buffer() -> UInt64 { UInt64(UInt(bitPattern: malloc(256)!)) }          // 32 words, by address: the kernel writes it while the call runs

/// The server's domain: every call is answered with its own word, by ipc_reply_recv.
func serve(_ s: Startup) -> Never {
    guard let given = s.take(HandleType.user0) else { Process.exit(code: 2) }
    let ep = given.release(), b = buffer()                                    // kept open: the Handle would close at its last use
    var r = sys(Call.ipcRecv, ep, b, 32, 0)
    while r.status == 0 { r = sys(Call.ipcReplyRecv, ep, r.r1, b, 1, r.r2, b) }
    Process.exit(code: 3)
}

func startServer() -> UInt64 {
    let ep = need(sys(Call.endpointCreate), "an endpoint")
    do throws(Status) {
        let bootfs = try Bootfs.map(image, me: domain)
        let child = try Spawn.load(bootfs, "athanor/userboot", me: domain, sched: Process.sched, authority: 0)
        var block = StartupBuilder()
        block.args = ["callbench", "serve"]
        block.add(HandleType.user0, raw: try child.give(ep, rights: Rights.reply.bits))
        try child.start(block)
    } catch { fail("the server starts", UInt64(error.rawValue)) }
    return ep
}

// MARK: threads of this domain

nonisolated(unsafe) var ping: UInt64 = 0, pong: UInt64 = 0
func answerer(_ unused: UInt64) {
    while sys(Call.signalWait, ping, 1, 0).status == 0 { _ = sys(Call.signalRaise, pong, 1) }
}

nonisolated(unsafe) var turns: UInt64 = 0
nonisolated(unsafe) var turning: UInt32 = 0              // 1: started, 2: to end, 3: ended
func yielder(_ unused: UInt64) {
    let word = address(of: &turns)
    _ = ath_xchg32(address(of: &turning), 1)
    while ath_load32(address(of: &turning)) != 2 { _ = ath_add64(word, 1); yieldSlice() }
    _ = ath_xchg32(address(of: &turning), 3)
}

/// Two threads that give way to each other on this core. A sample in which the other did not have exactly one turn for each of this one's is
/// taken again: something else ran.
func switches() {
    if startThread(yielder, 0) == 0 { fail("a thread starts") }
    while ath_load32(address(of: &turning)) != 1 { yieldSlice() }
    let word = address(of: &turns)
    var again = 0
    measure("thread.switch", batch: 64) {
        while true {
            let before = ath_load64(word), t = timed(32) { yieldSlice() }
            if ath_load64(word) &- before == 32 { return t }
            again += 1
            if again > 100_000 { fail("two threads take turns") }
        }
    }
    _ = ath_xchg32(address(of: &turning), 2)
    while ath_load32(address(of: &turning)) != 3 { yieldSlice() }
    if again > 0 { Log.write("callbench: thread.switch: " + String(again) + " samples taken again\n") }
}

// MARK: memory

let few: UInt64 = 16, many: UInt64 = 64

func memory() {
    let data = need(sys(Call.memCreate, many, 1), "memory")
    func mapTouchUnmap(_ pages: UInt64) {
        let at = sys(Call.vmMap, domain, data, 0, pages * pageBytes, 0, rw)
        if at.status != 0 { fail("a mapping", at.status) }
        var p: UInt64 = 0
        while p < pages { ath_touch(at.r1 + p * pageBytes); p += 1 }
        if sys(Call.vmUnmap, domain, at.r1, pages * pageBytes).status != 0 { fail("an unmapping") }
    }
    measure("vm.map_touch_unmap", batch: 16) { timed(16) { mapTouchUnmap(1) } }
    measure("vm.map_touch_unmap_64", batch: 1) { timed(1) { mapTouchUnmap(many) } }

    // Memory that may be executed: the first instruction of each page is a return.
    let code = need(sys(Call.memCreate, few, 3), "executable memory")
    let write = need(sys(Call.vmMap, domain, code, 0, few * pageBytes, 0, rw), "a mapping to write code")
    var p: UInt64 = 0
#if arch(arm64)
    while p < few { store64(write + p * pageBytes, 0xd65f_03c0); p += 1 }
#else
    while p < few { store64(write + p * pageBytes, 0xc3); p += 1 }
#endif
    _ = sys(Call.vmUnmap, domain, write, few * pageBytes)
    func run(_ at: UInt64) {
        var p: UInt64 = 0
        while p < few { unsafe unsafeBitCast(UInt(at + p * pageBytes), to: (@convention(c) () -> Void).self)(); p += 1 }
    }
    func read(_ at: UInt64) {
        var p: UInt64 = 0
        while p < few { ath_touch(at + p * pageBytes); p += 1 }
    }
    /// Maps the 16 pages afresh and times the map, or the first touch of each page.
    func fresh(_ memory: UInt64, _ prot: UInt64, timeMap: Bool, _ touch: (UInt64) -> Void) -> UInt64 {
        let a = ath_counter()
        let at = sys(Call.vmMap, domain, memory, 0, few * pageBytes, 0, prot)
        let b = ath_counter()
        if at.status != 0 { fail("a mapping", at.status) }
        touch(at.r1)
        let c = ath_counter()
        if sys(Call.vmUnmap, domain, at.r1, few * pageBytes).status != 0 { fail("an unmapping") }
        return timeMap ? b &- a : c &- b
    }
    measure("vm.read_map_16", batch: 1) { fresh(data, Prot.read, timeMap: true, read) }
    measure("vm.read_touch", batch: few) { fresh(data, Prot.read, timeMap: false, read) }
    measure("vm.exec_map_16", batch: 1) { fresh(code, rx, timeMap: true, run) }
    measure("vm.exec_touch", batch: few) { fresh(code, rx, timeMap: false, run) }
    let there = need(sys(Call.vmMap, domain, code, 0, few * pageBytes, 0, rx), "a mapping to run code")
    run(there)
    measure("vm.exec_protect_16", batch: 1) { timed(1) { _ = sys(Call.vmProtect, domain, there, few * pageBytes, rx) } }
}

// MARK: all of it, on the measuring thread

func measureAll() {
    var nobody: UInt32 = 0
    let word = address(of: &nobody)
    measure("call.addr_wake", batch: 64) { timed(64) { _ = sys(Call.addrWake, word, 1) } }       // nobody waits: a call and little else

    let ep = startServer(), b = buffer()
    func call() {
        let r = sys(Call.ipcCall, ep, b, 1, 7, 1, 0)
        if r.status != 0 { fail("a call", r.status) }
    }
    let first = sys(Call.ipcCall, ep, b, 1, 7, 1, UInt64(Clock.monotonic()) + 30_000_000_000)        // until the server has started; not for ever
    if first.status != 0 { fail("the server answers", first.status) }
    ping = need(sys(Call.signalCreate), "a signal"); pong = need(sys(Call.signalCreate), "a signal")
    if startThread(answerer, 0) == 0 { fail("a thread starts") }
    func there() {
        _ = sys(Call.signalRaise, ping, 1)
        let r = sys(Call.signalWait, pong, 1, 0)
        if r.status != 0 { fail("a wait", r.status) }
    }
    there()
    measure("ipc.round_trip.same_core", batch: 16) { timed(16, call) }
    measure("signal.round_trip.same_core", batch: 16) { timed(16, there) }
    if holders > 1 {
        rest(true)
        measure("ipc.round_trip.other_core", batch: 16) { timed(16, call) }
        measure("signal.round_trip.other_core", batch: 16) { timed(16, there) }
        rest(false)
    }
    measure("signal.raise_take", batch: 64) { timed(64) { _ = sys(Call.signalRaise, pong, 1); _ = sys(Call.signalWait, pong, 1, 0) } }
    switches()
    memory()
}

func measureProgram() -> Never {
    let sched = sys(Call.schedCreate, 0, 5, 2, 0, 0)                       // userboot's: fixed, priority 5, a slice of 2 ms
    if sched.status != 0 { Process.exit(code: 4) }
    Process.use(own: domain, sched: sched.r1)
    Log.write("callbench: measuring; no figure here has a limit\n")
    holders = max(1, min(load64(supportPage + ATH_SUPPORT_CORES * 8), 128))
    let page = need(sys(Call.memCreate, 1, 1), "a page")
    speeds = need(sys(Call.vmMap, domain, page, 0, pageBytes, 0, rw), "a page")
    var h: UInt64 = 0
    while h < holders { if startThread(holder, h, pages: 16) == 0 { fail("a thread starts") }; h += 1 }
    while ath_load32(address(of: &over)) == 0 { _ = sys(Call.addrWait, address(of: &over), 0, 0, 0) }        // this thread sleeps meanwhile
    for f in figures {
        Log.write("callbench: " + f.name + ": a tenth of the samples under " + String(f.low) + " ns, a tenth over " + String(f.high) + " ns; "
                  + String(samples) + " samples of " + String(f.batch) + "\n")
    }
    for f in figures { Log.write("callbench: budget name=" + f.name + " value=" + String(f.median) + " unit=ns\n") }
    Log.write("callbench: done, " + String(figures.count) + " figures\n")
    restart()
}

@_cdecl("user_main")
public func userMain(_ first: UInt64, _ bootfs: UInt64, _ systemLog: UInt64) {
    if bootfs == 0 {
        guard let s = try? Startup.run(at: first) else { while true {} }
        serve(s)
    }
    domain = first; image = bootfs
    floorInit(domain: first, sched: 0)
    measureProgram()
}
