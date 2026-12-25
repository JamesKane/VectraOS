// [BM] conformance: the ABI's rules, checked from EL0 on whichever arch runs it, by count (the controls in CMake expect one fewer). It is the
// kernel conformance suite for the calls: every handle-taking call refuses a null, a stale and a wrong-kind handle in the order bad handle, no rights,
// invalid; memory (map, protect, unmap, resize, limits) leaks no frame it can see; endpoints, signals and wait sets poll and time out; address waits
// refuse a changed word; domains end with their code; a trap is its thread's fault; scheduling contexts are configured, read and bound, and a thread yields; every core that
// runs threads runs one while a spinner for each core reported spins, waiting for events as it does. Nothing here is timed.
import Sys

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var total = 0

func check(_ ok: Bool, _ what: StaticString, got: UInt64? = nil) {
    total += 1
    if ok { passed += 1 } else {
        Log.write("athanor: conformance: FAILED: "); log(what)
        if let got { Log.write(" (status 0x" + String(got, radix: 16) + ")") }
        Log.write("\n")
    }
}
func expect(_ got: UInt64, _ want: UInt64, _ what: StaticString) { check(got == want, what, got: got) }

enum S { static let ok: UInt64 = 0, badHandle: UInt64 = 1, noRights: UInt64 = 2, invalid: UInt64 = 3, wouldBlock: UInt64 = 4, noMemory: UInt64 = 5, revoked: UInt64 = 0x0e, busy: UInt64 = 0xa, timedOut: UInt64 = 0x15, limit: UInt64 = 0x1a }

/// The calls that take a handle first, with what else they need so that only the handle is wrong.
func handleCalls(_ h: UInt64) -> [(StaticString, UInt64)] {
    [("cap_attenuate", sys(Call.capAttenuate, h, 1).status), ("cap_copy", sys(Call.capCopy, h, 1).status), ("cap_info", sys(Call.capInfo, h).status),
     ("vm_map", sys(Call.vmMap, h, h, 0, 4096, 0, Prot.read).status), ("thread_start", sys(Call.threadStart, h).status), ("thread_info", sys(Call.threadInfo, h).status),
     ("badge_mint", sys(Call.badgeMint, h, 1).status), ("signal_raise", sys(Call.signalRaise, h, 1).status), ("signal_wait", sys(Call.signalWait, h, 1, 1).status),
     ("waitset_watch", sys(Call.waitsetWatch, h, h, 1, 1).status), ("domain_kill", sys(Call.domainKill, h, 0).status), ("fault_bind", sys(Call.faultBind, h, h).status),
     ("domain_info", sys(Call.domainInfo, h).status), ("ipc_call", sys(Call.ipcCall, h, 0, 0, 0, 0).status),
     ("sched_info", sys(Call.sched, SchedOp.info, h).status), ("sched_bind", sys(Call.sched, SchedOp.bind, h, h).status)]
}

func precedence() throws(Status) {
    // A null handle, a stale one (closed) and one of the wrong kind are all bad handles, on every call that takes one.
    let signal = try Signal.create()
    let stale = try Signal.create()
    let staleRaw = stale.raw
    _ = sys(Call.capClose, staleRaw)
    for (name, status) in handleCalls(0) { expect(status, S.badHandle, name) }
    for (name, status) in handleCalls(staleRaw) { expect(status, S.revoked, name) }
    // A Signal is not a Memory, a Thread or an Endpoint: calls that want those say bad handle too.
    expect(sys(Call.threadStart, signal.raw).status, S.badHandle, "thread_start wants a thread")
    expect(sys(Call.badgeMint, signal.raw, 1).status, S.badHandle, "badge_mint wants an endpoint")
    expect(sys(Call.vmMap, Process.own, signal.raw, 0, 4096, 0, Prot.read).status, S.badHandle, "vm_map wants a memory")
    expect(sys(Call.signalRaise, Process.own, 1).status, S.badHandle, "signal_raise wants a signal")
    // Rights come before arguments: a signal without RAISE refuses before looking at the bits, and rights only shrink.
    let waitOnly = sys(Call.capCopy, signal.raw, 1 << 9 | 1)                                    // WAIT and GRANT
    check(waitOnly.status == S.ok, "copy with fewer rights")
    expect(sys(Call.signalRaise, waitOnly.r1, 1).status, S.noRights, "raise without RAISE")
    expect(sys(Call.capCopy, waitOnly.r1, 1 << 8).status, S.noRights, "a copy never widens")
    expect(sys(Call.capAttenuate, waitOnly.r1, 1 << 9).status, S.ok, "attenuate drops GRANT in place")
    expect(sys(Call.capCopy, waitOnly.r1, 1 << 9).status, S.noRights, "copy needs GRANT")
    // A contiguous memory (flag bit 4) is a driver's: it wants a Stream, after what no such memory may be and before the other arguments.
    for (flags, what) in [(18, "contiguous and executable"), (20, "contiguous and resizable"), (24, "contiguous and paged"), (34, "uncached and executable"), (36, "uncached and resizable"), (40, "uncached and paged"), (64, "a flag there is not")] as [(UInt64, StaticString)] {
        expect(sys(Call.memCreate, 1, flags, 1, 0, 0, 0).status, S.invalid, what)
    }
    expect(sys(Call.memCreate, 1, 16, 0, 0, 0, 0).status, S.badHandle, "a contiguous memory without a stream")
    expect(sys(Call.memCreate, 0, 16, 0, 0, signal.raw, 1).status, S.badHandle, "a contiguous memory wants a Stream, not a Signal")
    expect(sys(Call.memCreate, 1, 16, 0, 0, staleRaw, 0).status, S.revoked, "a contiguous memory of a stale handle")
    let info = sys(Call.capInfo, signal.raw)
    check(info.status == S.ok && info.r1 == 6, "cap_info names the kind")
    // Arguments last: with the right handle and rights, nonsense is invalid.
    expect(sys(Call.memCreate, 0, 0, 0, 0).status, S.invalid, "mem_create of no pages")
    expect(sys(Call.signalWait, signal.raw, 0, 1).status, S.invalid, "signal_wait of an empty mask")
    expect(sys(Call.signalWait, signal.raw, 1, 1).status, S.wouldBlock, "signal_wait polls")
    expect(sys(Call.signalWait, signal.raw, 1, UInt64(Clock.monotonic()) + 1_000_000).status, S.timedOut, "signal_wait times out")
    expect(sys(99).status, 0x06, "a call past the ceiling is unsupported")
    expect(sys(0).status, 0x06, "call 0 is unsupported")
    _ = sys(Call.capClose, waitOnly.r1)
    _ = sys(Call.capClose, signal.raw)
}

/// The load words of the support page: the frames are counted and some of them free, and the cores' running time adds up to something (this
/// program is running) and does not run backwards.
func loadWords() {
    let (total, free) = Load.frames
    check(total > 0 && free > 0 && free < total, "the support page counts the frames", got: free)
    var all: UInt64 = 0, c = 0
    while c < Load.cores { all += Load.busyNanoseconds(core: c); c += 1 }
    check(Load.cores > 0 && all > 0, "the cores report time spent running", got: all)
    var later: UInt64 = 0
    c = 0
    while c < Load.cores { later += Load.busyNanoseconds(core: c); c += 1 }
    check(later >= all, "running time does not run backwards", got: later)
}

func memory() throws(Status) {
    let m = try Memory.create(pages: 4)
    let at = try Memory.map(m, length: 4 * 4096, Prot.read | Prot.write)
    store64(at, 0x1234); store64(at + 3 * 4096, 0x5678)
    check(load64(at) == 0x1234 && load64(at + 3 * 4096) == 0x5678, "a mapped page holds what is stored")
    expect(sys(Call.vmProtect, Process.own, at, 4096, Prot.read).status, S.ok, "protect to read only")
    check(sys(Call.vmProtect, Process.own, at, 4096, Prot.read | Prot.write | Prot.exec).status != S.ok, "never writable and executable")
    expect(sys(Call.vmUnmap, Process.own, at, 4 * 4096).status, S.ok, "unmap")
    expect(sys(Call.vmUnmap, Process.own, at + 1, 4096).status, S.invalid, "unmap of an unaligned address")
    expect(sys(Call.vmMap, Process.own, m.raw, 0, 4096 * 5, 0, Prot.read).status, S.invalid, "map past the memory's end")
    let readOnly = sys(Call.capCopy, m.raw, 1 << 8)
    check(readOnly.status == S.ok, "a read-only copy")
    expect(sys(Call.vmMap, Process.own, readOnly.r1, 0, 4096, 0, Prot.write).status, S.noRights, "a read-only handle never maps writable")
    _ = sys(Call.capClose, readOnly.r1)
    // A resizable memory: past its size is not there; resize moves it, and shrinking takes pages from the mappings.
    let r = sys(Call.memCreate, 2, 4, 8, 0)
    check(r.status == S.ok, "a resizable memory")
    let old = sys(Call.mem, 0, r.r1, 4)
    check(old.status == S.ok && old.r1 == 2, "resize returns the old size")
    check(sys(Call.mem, 0, r.r1, 9).status != S.ok, "resize past max")
    expect(sys(Call.mem, 0, m.raw, 2).status, S.noRights, "resize needs the resizable handle")
    _ = sys(Call.capClose, r.r1)
    // Memory is returned: the frames an allocate-and-close cycle took are back, as far as a program can see (the kernel's own count is in the boot).
    var round = 0
    while round < 8 {
        guard let h = try? Memory.create(pages: 64, eager: true) else { check(false, "eager memory"); break }
        _ = h
        round += 1
    }
    check(round == 8, "eager memory made and closed eight times")
}

/// The support page is every program's: nothing maps over it, by an address named or one the kernel picks, and nothing takes it away. A map that
/// is let through is protected as it is, which gives the pages there its access, and written to, in the page's word 7, which is zero for good: any program
/// sees whether that reached it.
func supportPageStays() throws(Status) {
    let m = try Memory.create(pages: 4)
    let word = supportPage + 7 * 8
    for (at, pages) in [(supportPage, 1), (supportPage - 4096, 2), (supportPage - 4096, 3), (supportPage, 2)] as [(UInt64, UInt64)] {
        let r = sys(Call.vmMap, Process.own, m.raw, 0, pages * 4096, at, Prot.read | Prot.write)
        expect(r.status, S.invalid, "a map over the support page")
        if r.status == S.ok { _ = sys(Call.vmProtect, Process.own, at, pages * 4096, Prot.read | Prot.write); store64(word, 0x5afe); break }
        expect(sys(Call.vmProtect, Process.own, at, pages * 4096, Prot.read | Prot.write).status, S.invalid, "a protect over the support page")
        expect(sys(Call.vmUnmap, Process.own, at, pages * 4096).status, S.ok, "an unmap over the support page finds nothing")
    }
    check(load64(word) == 0 && load64(supportPage) != 0, "the support page is there, and nobody wrote to it", got: load64(word))
    // Every address given out: ranges as long as there is room for, halved until one page finds none. (The list's room is there before: no heap meanwhile.)
    let big = try Memory.create(pages: 1 << 26)
    var at: [UInt64] = [], length: [UInt64] = [], pages: UInt64 = 1 << 26, over = false
    at.reserveCapacity(256); length.reserveCapacity(256)
    while pages > 0, at.count < 256 {
        let r = sys(Call.vmMap, Process.own, big.raw, 0, pages * 4096, 0, Prot.read)
        if r.status != S.ok { pages /= 2; continue }
        at.append(r.r1); length.append(pages * 4096)
        if r.r1 <= supportPage, r.r1 + pages * 4096 > supportPage { over = true }
    }
    for i in at.indices { _ = sys(Call.vmUnmap, Process.own, at[i], length[i]) }
    check(pages == 0 && at.count > 1, "all of user space mapped and unmapped", got: UInt64(at.count))
    check(!over && load64(supportPage) != 0, "no address given out reaches the support page")
}

/// Memory runs out: eager memories (zeroed frames) are made until the kernel refuses, with a status that says why; closed, the frames come back and
/// as many are made again. (The kernel's own count of frames leaked is the boot's.)
func outOfMemory() {
    let pages: UInt64 = 16384                                                  // 64 MiB each
    var made: [UInt64] = []
    var refused: UInt64 = 0
    while made.count < 4096 {
        let r = sys(Call.memCreate, pages, 1)
        if r.status != S.ok { refused = UInt64(r.status); break }
        made.append(r.r1)
    }
    check(made.count > 0 && (refused == S.noMemory || refused == 0x07 || refused == 0x1a), "memory refused when it runs out, with a status that says so", got: refused)
    let first = made.count
    for h in made { _ = sys(Call.capClose, h) }
    made.removeAll()
    var again = 0
    while again < first / 2 {
        let r = sys(Call.memCreate, pages, 1)
        if r.status != S.ok { break }
        made.append(r.r1)
        again += 1
    }
    check(again == first / 2, "the frames of closed memories are made again", got: UInt64(again))
    for h in made { _ = sys(Call.capClose, h) }
}

/// More objects of a kind at once than a small machine's 510: Memories, Signals, Doorbells and Endpoints, 600 of each, each kind's handles in a domain
/// of its own (a domain has 15,456), which never runs. Those ended, every frame is back; and as many are made once more.
func manyObjects() {
    /// The frames free: the kernel counts them again when a domain is made.
    func free() -> UInt64 {
        let d = sys(Call.domainCreate, 0), n = load64(supportPage + 9 * 8)
        _ = sys(Call.domainKill, d.r1, 0); _ = sys(Call.capClose, d.r1)
        return n
    }
    let each: UInt64 = 600, bell = sys(Call.signalCreate).r1, before = free()
    var round = 0
    while round < 2 {
        var holders: [UInt64] = [], made: UInt64 = 0, kind = 0
        while kind < 4 {
            let holder = sys(Call.domainCreate, 0)
            guard holder.status == S.ok else { break }
            holders.append(holder.r1)
            var n: UInt64 = 0
            while n < each {
                let o = kind == 0 ? sys(Call.memCreate, 1, 0) : kind == 1 ? sys(Call.signalCreate) : kind == 2 ? sys(Call.doorbell, DoorbellOp.create, bell, 1, 2) : sys(Call.endpointCreate)
                guard o.status == S.ok else { break }
                let kept = sys(Call.capCopy, o.r1, sys(Call.capInfo, o.r1).r2, holder.r1)
                _ = sys(Call.capClose, o.r1)
                guard kept.status == S.ok else { break }
                n += 1
            }
            made += n
            kind += 1
        }
        expect(made, 4 * each, "600 Memories, Signals, Doorbells and Endpoints at once")
        let during = free()
        check(during + 4 * each <= before, "each of them has a frame", got: before - during)
        for d in holders { _ = sys(Call.domainKill, d, 0); _ = sys(Call.capClose, d) }
        var after = free(), looks = 1
        while after < before, looks < 5 { after = free(); looks += 1 }                                  // another program may be starting or ending beside this one
        check(after >= before, "their frames are back", got: before &- after)
        round += 1
    }
    _ = sys(Call.capClose, bell)
}

func ipc() throws(Status) {
    let ep = try Endpoint.create()
    var m = Message()
    check((try? Endpoint.receive(ep, into: &m, deadline: 1)) == nil, "a poll of an empty endpoint does not block")
    expect(sys(Call.ipcRecv, ep.raw, 0, 0, 1).status, S.wouldBlock, "ipc_recv polls would_block")
    let badge = try Endpoint.badge(ep, value: 7)
    expect(sys(Call.badgeMint, badge.raw, 1).status, S.badHandle, "a badge is not an endpoint")
    let set = try WaitSet.create()
    let sig = try Signal.create()
    try WaitSet.watch(set, sig, mask: 1, cookie: 42)
    var events = Events()
    check((try? WaitSet.wait(set, into: &events, deadline: 1)) == nil, "an idle wait set polls would_block")
    try Signal.raise(sig, 1)
    try WaitSet.wait(set, into: &events, deadline: 1)
    check(events.count == 1 && events.cookie(0) == 42, "the wait set reports the signal's cookie")
    // An address wait refuses a word that has changed, and wakes nobody when nobody waits.
    var word: UInt64 = 5
    expect(sys(Call.addrWait, address(of: &word), 4, UInt64(Clock.monotonic()) + 1_000_000, 0).status, S.wouldBlock, "addr_wait on a changed word")
    expect(sys(Call.addrWait, address(of: &word), 5, UInt64(Clock.monotonic()) + 1_000_000, 0).status, S.timedOut, "addr_wait times out")
    let woken = sys(Call.addrWake, address(of: &word), 1)
    check(woken.status == S.ok && woken.r1 == 0, "addr_wake with no waiter")
    _ = sys(Call.capClose, set.raw)
}

func life() throws(Status) {
    let d = try Domain.create()
    var i = try Domain.info(d)
    check(i.state == 0 && i.threads == 0, "a new domain is live with no thread")
    try Domain.kill(d, code: 0x77)
    i = try Domain.info(d)
    check(i.state == 2 && i.code == 0x77, "a killed domain is dead with its code")
    let noKill = sys(Call.capCopy, d.raw, 1 << 2)                                               // INSPECT only
    check(noKill.status == S.ok, "a copy without KILL")
    expect(sys(Call.domainKill, noKill.r1, 1).status, S.noRights, "kill needs KILL")
    _ = sys(Call.capClose, noKill.r1)
}

/// 256 pages mapped, touched and unmapped in this domain: how many more pages it has after each step than before.
func pagesOfAMapping() throws(Status) -> (mapped: UInt64, touched: UInt64, unmapped: UInt64) {
    let me = Process.own, memory = try Memory.create(pages: 256), before = sys(Call.domainInfo, me, 1).r2
    let at = try Memory.map(memory, length: 256 * 4096, Prot.read | Prot.write), mapped = sys(Call.domainInfo, me, 1).r2
    var p: UInt64 = 0
    while p < 256 { _ = ath_xchg32(at + p * 4096, 1); p += 1 }
    let touched = sys(Call.domainInfo, me, 1).r2
    try Memory.unmap(at, length: 256 * 4096)
    return (mapped &- before, touched &- before, sys(Call.domainInfo, me, 1).r2 &- before)
}
func usage() throws(Status) {
    _ = try pagesOfAMapping()                                                                    // the pages of this code and its stack come now
    let more = try pagesOfAMapping()
    check(more.mapped == 0, "a mapping not touched has no page", got: more.mapped)
    check(more.touched == 256, "a page counts once it is touched", got: more.touched)
    check(more.unmapped == 0, "and no longer once it is unmapped", got: more.unmapped)
    let first = sys(Call.domainInfo, Process.own, 1).r1, second = sys(Call.domainInfo, Process.own, 1).r1
    check(first > 0 && second > first, "a running thread's time is in its domain's, and grows", got: second)
    let idle = try Domain.create()
    check(sys(Call.domainInfo, idle.raw, 1).r1 == 0, "a domain with no thread has had no time")
    expect(sys(Call.domainInfo, Process.own, 3).status, S.invalid, "domain_info of something it doesn't know")
}

// A budget is made whole each period: a thread allowed 1 tick in 4 spins until 20 ms have passed, which takes several periods. Were the
// budget never refilled, the thread would never run again and this would not return (the boot's line would not come).
nonisolated(unsafe) var budgetDone: UInt32 = 0
func spinPastBudget(_ arg: UInt64) {
    let end = Clock.monotonic() + 20_000_000
    while Clock.monotonic() < end {}
    _ = ath_xchg32(address(of: &budgetDone), 1)
    _ = sys(Call.addrWake, address(of: &budgetDone), 1)
}
func budgets() {
    let s = sys(Call.schedCreate, 0, 5, 1, 1, 4)                                                   // fixed, priority 5, 1-tick quantum, 1 tick per 4
    expect(s.status, S.ok, "a budgeted SchedContext")
    guard s.status == S.ok else { return }
    check(startThread(spinPastBudget, 0, sched: s.r1) != 0, "a thread under a budget starts")
    while ath_load32(address(of: &budgetDone)) == 0 { _ = sys(Call.addrWait, address(of: &budgetDone), 0, 0, 0) }
    check(true, "a budgeted thread ran past its first period's budget: the budget was refilled")
}

// sched (call 36): CONFIGURE, INFO, BIND and YIELD, the rights each needs, and what each does that a program can see.
func w1(_ kind: UInt64, _ priority: UInt64, _ quantum: UInt64) -> UInt64 { kind | priority << 8 | quantum << 32 }
func w2(_ budget: UInt64, _ period: UInt64) -> UInt64 { budget | period << 32 }

nonisolated(unsafe) var boundGate: UInt32 = 0
nonisolated(unsafe) var boundDone: UInt32 = 0
nonisolated(unsafe) var boundContext: UInt64 = 0
/// Runs until its context has throttled it once. How long that takes is the machine's (a core that loses its time uses few slices); the limit
/// is for a kernel that never throttles.
func spinWhenLet(_ arg: UInt64) {
    while ath_load32(address(of: &boundGate)) == 0 { _ = sys(Call.addrWait, address(of: &boundGate), 0, 0, 0) }
    let end = Clock.monotonic() + 20_000_000_000
    while Clock.monotonic() < end, sys(Call.sched, SchedOp.info, boundContext).r4 == 0 {}
    _ = ath_xchg32(address(of: &boundDone), 1)
    _ = sys(Call.addrWake, address(of: &boundDone), 1)
}

func scheduling() {
    let made = sys(Call.schedCreate, 0, 5, 2, 0, 0)
    expect(made.status, S.ok, "a SchedContext to configure")
    guard made.status == S.ok else { return }
    let s = made.r1
    var i = sys(Call.sched, SchedOp.info, s)
    check(i.status == S.ok && i.r1 == w1(0, 5, 2) && i.r2 == 0 && i.r4 == 0, "sched INFO says what sched_create made", got: i.r1)
    expect(sys(Call.sched, SchedOp.configure, s, w1(1, 9, 3), w2(4, 8)).status, S.ok, "sched CONFIGURE")
    i = sys(Call.sched, SchedOp.info, s)
    check(i.status == S.ok && i.r1 == w1(1, 9, 3) && i.r2 == w2(4, 8), "sched INFO says what CONFIGURE set", got: i.r1)
    check(Int64(bitPattern: i.r3) <= 4, "a context given a budget has at most that budget", got: i.r3)
    expect(sys(Call.sched, SchedOp.configure, s, w1(0, 9, 3), w2(2, 8)).status, S.ok, "CONFIGURE to a smaller budget")
    i = sys(Call.sched, SchedOp.info, s)
    check(Int64(bitPattern: i.r3) <= 2, "a smaller budget cuts what remains", got: i.r3)
    expect(sys(Call.sched, SchedOp.configure, s, w1(0, 9, 3), w2(8, 8)).status, S.ok, "CONFIGURE to a larger budget")
    i = sys(Call.sched, SchedOp.info, s)
    check(Int64(bitPattern: i.r3) <= 2, "a larger budget is no refill", got: i.r3)
    expect(sys(Call.sched, SchedOp.configure, s, w1(0, 9, 0), 0).status, S.invalid, "CONFIGURE refuses a quantum of 0")
    expect(sys(Call.sched, SchedOp.configure, s, w1(0, 9, 1), w2(3, 0)).status, S.invalid, "CONFIGURE refuses a budget without a period")
    expect(sys(Call.sched, SchedOp.configure, s, w1(0, 9, 1) | 1 << 16, 0).status, S.invalid, "CONFIGURE refuses bits 16 to 31 of w1")
    expect(sys(Call.sched, SchedOp.configure, s, w1(2, 9, 1), 0).status, 0x06, "CONFIGURE to the Deadline kind is unsupported")
    expect(sys(Call.sched, 9, s).status, S.invalid, "an unknown sched op is invalid")
    i = sys(Call.sched, SchedOp.info, s)
    check(i.r1 == w1(0, 9, 3) && i.r2 == w2(8, 8), "a refused CONFIGURE changes nothing", got: i.r1)
    // Rights: CONFIGURE needs MANAGE, INFO INSPECT, BIND the context's BIND and the thread's MANAGE. The context a program's parent gave it
    // (BIND and GRANT) is not the program's to change.
    let inspectOnly = sys(Call.capCopy, s, 1 << 2), bindOnly = sys(Call.capCopy, s, 1 << 8)
    check(inspectOnly.status == S.ok && bindOnly.status == S.ok, "copies of a context with fewer rights")
    expect(sys(Call.sched, SchedOp.configure, inspectOnly.r1, w1(0, 9, 1), 0).status, S.noRights, "CONFIGURE needs MANAGE")
    expect(sys(Call.sched, SchedOp.info, inspectOnly.r1).status, S.ok, "INFO with INSPECT alone")
    expect(sys(Call.sched, SchedOp.info, bindOnly.r1).status, S.noRights, "INFO needs INSPECT")
    expect(sys(Call.sched, SchedOp.configure, Process.sched, w1(0, 200, 1), 0).status, S.noRights, "a program cannot change the context its parent gave it")
    expect(sys(Call.sched, SchedOp.info, Process.own).status, S.badHandle, "INFO wants a SchedContext")
    // BIND: a thread made under this program's context, bound to a budgeted one before it runs, is throttled by that one's budget.
    let budgeted = sys(Call.schedCreate, 0, 5, 1, 1, 4)                                            // 1 tick in 4
    expect(budgeted.status, S.ok, "a budgeted SchedContext to bind to")
    let t = startThread(spinWhenLet, 0)
    check(t != 0, "a thread to bind")
    guard budgeted.status == S.ok, t != 0 else { return }
    let noManage = sys(Call.capCopy, t, 1 << 2 | 1 << 8)                                          // INSPECT and START
    expect(sys(Call.sched, SchedOp.bind, noManage.r1, budgeted.r1).status, S.noRights, "BIND needs MANAGE on the thread")
    expect(sys(Call.sched, SchedOp.bind, t, inspectOnly.r1).status, S.noRights, "BIND needs BIND on the context")
    expect(sys(Call.sched, SchedOp.bind, budgeted.r1, budgeted.r1).status, S.badHandle, "BIND wants a thread")
    expect(sys(Call.sched, SchedOp.bind, t, t).status, S.badHandle, "BIND wants a SchedContext")
    expect(sys(Call.sched, SchedOp.bind, t, bindOnly.r1).status, S.ok, "BIND with the context's BIND alone")
    expect(sys(Call.sched, SchedOp.bind, t, budgeted.r1).status, S.ok, "BIND to the budgeted context")
    boundContext = budgeted.r1
    _ = ath_xchg32(address(of: &boundGate), 1)
    _ = sys(Call.addrWake, address(of: &boundGate), 1)
    while ath_load32(address(of: &boundDone)) == 0 { _ = sys(Call.addrWait, address(of: &boundDone), 0, 0, 0) }
    let after = sys(Call.sched, SchedOp.info, budgeted.r1)
    check(after.status == S.ok && after.r4 > 0, "the bound thread ran under its new context's budget and was throttled", got: after.r4)
    var state = sys(Call.threadInfo, t)
    while state.status == S.ok, state.r1 != 4 { yieldSlice(); state = sys(Call.threadInfo, t) }
    expect(sys(Call.sched, SchedOp.bind, t, budgeted.r1).status, S.invalid, "BIND of an ended thread is invalid")
    // YIELD: the caller goes to the back of its level and runs on; it takes no handle.
    expect(sys(Call.sched, SchedOp.yield).status, S.ok, "YIELD")
    for h in [noManage.r1, t, budgeted.r1, inspectOnly.r1, bindOnly.r1, s] { _ = sys(Call.capClose, h) }
}

// An exception that is neither a call nor an abort is the thread's fault (ath-domain(2)): kind 2, the address its pc, and the machine's word for what
// it was in the syndrome. The endpoint's verdict ends that thread alone.
nonisolated(unsafe) var trapWitness: UInt8 = 0
/// Adds one to a byte that holds 255: Swift's own trap (brk on arm64, ud2 on amd64).
func swiftTrap(_ byte: UInt64) { trapWitness = UInt8(truncatingIfNeeded: byte) + 1 }

/// The next fault on `ep` (this domain's), which ends thread `t`: whether it is kind 2 at its own pc with `code` as what it was, and the thread
/// then ended.
func trapFaults(_ ep: borrowing Handle, _ t: UInt64, code: UInt64, _ what: StaticString) {
    var m = Message()
    guard t != 0, let got = try? Endpoint.receive(ep, into: &m, deadline: UInt64(Clock.monotonic()) + 20_000_000_000) else { check(false, what); return }
    check(got.fromKernel && m.count == 8 && m[1] == 2 && m[2] == m[3] && m[3] != 0 && m[5] >> trapShift == code && m[7] == 0, what, got: m[5])
    m.count = 0; m.handleCount = 0
    try? Endpoint.reply(got.token, tag: 2, &m)
    var state = sys(Call.threadInfo, t)
    while state.status == S.ok, state.r1 != 4 { yieldSlice(); state = sys(Call.threadInfo, t) }
    check(state.status == S.ok, "the trapped thread ended, and this one goes on", got: state.status)
    _ = sys(Call.capClose, t)
}
func traps() throws(Status) {
    let ep = try Endpoint.create()
    expect(sys(Call.faultBind, Process.own, ep.raw).status, S.ok, "faults bound to this program's endpoint")
    trapFaults(ep, startThread(swiftTrap, 255), code: swiftTrapCode, "a Swift trap is the thread's fault at its pc")
#if arch(arm64)
    // A pc EL0 may set but not use. (A misaligned sp faults the same way on hardware; QEMU does not check it.)
    let stack = try Memory.map(try Memory.create(pages: 1), length: 4096, Prot.read | Prot.write)
    let t = sys(Call.threadCreate, Process.own, Process.sched, UInt64(unsafe unsafeBitCast(swiftTrap as @convention(c) (UInt64) -> Void, to: UInt.self)) + 2, stack + 4096, 0, 0)
    check(t.status == S.ok && sys(Call.threadStart, t.r1).status == S.ok, "a thread with a misaligned pc starts")
    trapFaults(ep, t.r1, code: 0x22, "a misaligned pc is the thread's fault at that pc")
    try Memory.unmap(stack, length: 4096)
#endif
    _ = sys(Call.faultBind, Process.own, 0)
}
#if arch(arm64)
let swiftTrapCode: UInt64 = 0x3c, trapShift: UInt64 = 26          // ESR_EL1's exception class: brk
#else
let swiftTrapCode: UInt64 = 6, trapShift: UInt64 = 32             // the vector: an invalid opcode
#endif

// The deadline queue has no capacity: more timed waits than the 80 a core once held all block, and each ends as its wait does (here a raise),
// never `limit`. (Where the kernel places them is its own; the host test DeadlineTests holds many on one core.)
let timedWaiters = 100
nonisolated(unsafe) var waitersReady: UInt32 = 0
nonisolated(unsafe) var waitersDone: UInt32 = 0
nonisolated(unsafe) var waitersWrong: UInt32 = 0
func timedWaiter(_ signal: UInt64) {
    _ = ath_add32(address(of: &waitersReady), 1)
    let r = sys(Call.signalWait, signal, 1, UInt64(Clock.monotonic()) + 60_000_000_000)
    if r.status != S.ok { _ = ath_add32(address(of: &waitersWrong), 1) }
    _ = ath_add32(address(of: &waitersDone), 1)
    _ = sys(Call.addrWake, address(of: &waitersDone), 1)
}
func manyTimedWaits() {
    var signals: [UInt64] = [], threads: [UInt64] = []
    var k = 0
    while k < timedWaiters {
        let sig = sys(Call.signalCreate)
        guard sig.status == S.ok else { break }
        signals.append(sig.r1)
        let t = startThread(timedWaiter, sig.r1, pages: 4)
        guard t != 0 else { break }
        threads.append(t)
        k += 1
    }
    check(threads.count == timedWaiters, "100 threads that wait with a deadline", got: UInt64(threads.count))
    while ath_load32(address(of: &waitersReady)) < UInt32(threads.count) { yieldSlice() }
    for sig in signals { _ = sys(Call.signalRaise, sig, 1) }
    while true {
        let done = ath_load32(address(of: &waitersDone))
        if done >= UInt32(threads.count) { break }
        _ = sys(Call.addrWait, address(of: &waitersDone), UInt64(done), 0, 0)
    }
    expect(UInt64(ath_load32(address(of: &waitersWrong))), 0, "every timed wait of 100 blocked and ended with its raise, none refused")
    for h in threads { _ = sys(Call.capClose, h) }
    for h in signals { _ = sys(Call.capClose, h) }
}

// Every core runs this program's threads: a spinner for each core the support page reports, each ending only once the busy time of every core that
// runs threads has moved since it began. Together they keep every such core busy until each has run one, so they end; a core that stops running
// threads leaves them spinning until the boot's limit. A core runs threads if the support page reports it and it has run one before this program
// checks: with `athanor.cores=N` the others never do (cores(7)), and the boot's own line says whether every core ran threads.
// A spinner for each core REPORTED, not for each that runs threads: this thread's own core is one of those, and this thread sleeps while they spin.
// Its core is then idle, and only a spinner left over, waiting in some core's queue, brings it back to work. With one for each core that runs
// threads, a spinner that lands on a core not counted leaves none over: this core stays idle, and a spinner that began after this thread's last run
// waits for its busy time for ever. With one for each core reported there is always one over until this thread sleeps. Nothing here is timed.
nonisolated(unsafe) var spinnersDone: UInt32 = 0
nonisolated(unsafe) var spinnersSatisfied: UInt32 = 0
nonisolated(unsafe) var spinnersStarted: UInt32 = 0xffff_ffff       // set once every spinner has started
nonisolated(unsafe) var runningCores: UInt64 = 0                 // a bit for each core judged
nonisolated(unsafe) var waitsReturned: UInt32 = 0
@_extern(c, "conf_wait_hints") func confWaitHints()
/// Each also waits as a contended lock of Swift's does (Wait.S), over and over while it spins, so on whichever cores it runs: a wait that faulted would
/// end this program, and one that nothing ended would leave it spinning.
func spinUntilEveryCoreRan(_ unused: UInt64) {
    let n = Load.cores, mask = runningCores
    var began = InlineArray<16, UInt64>(repeating: 0)
    var c = 0
    while c < n { began[c] = Load.busyNanoseconds(core: c); c += 1 }
    var all = false
    while !all {
        all = true
        confWaitHints()
        c = 0
        while c < n { if mask >> UInt64(c) & 1 != 0, Load.busyNanoseconds(core: c) <= began[c] { all = false }; c += 1 }
    }
    // It spins on until every spinner has seen every core move: one that ended first could leave a core idle that a later one still waits for.
    _ = ath_add32(address(of: &waitsReturned), 1)
    _ = ath_add32(address(of: &spinnersSatisfied), 1)
    while ath_load32(address(of: &spinnersSatisfied)) < ath_load32(address(of: &spinnersStarted)) {}
    _ = ath_add32(address(of: &spinnersDone), 1)
    _ = sys(Call.addrWake, address(of: &spinnersDone), 64)
}
func everyCore() {
    var cores = 0, c = 0
    while c < Load.cores { if Load.busyNanoseconds(core: c) != 0 { runningCores |= 1 << UInt64(c); cores += 1 }; c += 1 }
    check(cores >= 1, "the support page reports a core that has run threads", got: UInt64(cores))
    var threads: [UInt64] = []
    while threads.count < Load.cores {
        let t = startThread(spinUntilEveryCoreRan, 0)
        guard t != 0 else { break }
        threads.append(t)
    }
    check(threads.count == Load.cores, "a spinner for every core the support page reports", got: UInt64(threads.count))
    _ = ath_xchg32(address(of: &spinnersStarted), UInt32(threads.count))
    while true {
        let done = ath_load32(address(of: &spinnersDone))
        if Int(done) >= threads.count { break }
        _ = sys(Call.addrWait, address(of: &spinnersDone), UInt64(done), 0, 0)
    }
    check(true, "every core that runs threads ran one while the spinners spun")
    check(Int(ath_load32(address(of: &waitsReturned))) == threads.count, "each spinner's waits for an event came back", got: UInt64(ath_load32(address(of: &waitsReturned))))
    for t in threads {
        var state = sys(Call.threadInfo, t)
        while state.status == S.ok, state.r1 != 4 { yieldSlice(); state = sys(Call.threadInfo, t) }
        _ = sys(Call.capClose, t)
    }
}

func run() throws(Status) -> UInt64 {
    try precedence(); loadWords(); everyCore(); try memory(); try supportPageStays(); outOfMemory(); manyObjects(); try ipc(); try life(); try usage(); budgets(); scheduling(); try traps(); manyTimedWaits()
    Log.write("athanor: conformance: " + String(passed) + " of " + String(total) + (passed == total ? " checks passed\n" : " checks FAILED\n"))
    return passed == total ? 0 : 1
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
