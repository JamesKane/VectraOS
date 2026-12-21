// [BM] dispatchtest: one IPCDispatcher thread serves two endpoints, a signal, a wake and a timer, while client threads call both endpoints.
// Checked: every call is answered in order per endpoint, the signal's bits arrive, the wake ran once or more, the timer fired at or after its time,
// and unwatching an endpoint then closing it ends cleanly.
import Sys
import IPC

final class Tally: @unchecked Sendable {
    var seen1: [UInt64] = [], seen2: [UInt64] = []
    var bits: UInt64 = 0, wakes = 0, timer = false, answered = 0
}

let tally = Locked(Tally())

func callOn(_ raw: UInt64, tag: UInt64) -> UInt64 {
    let h = Handle(raw: raw)
    var m = Message()
    m[0] = tag; m.count = 1
    let r = (try? Endpoint.call(h, tag: tag, &m)) ?? 0xdead
    _ = h.release()
    return r
}

func run() throws(Status) -> UInt64 {
    let d = try IPCDispatcher()
    let e1 = try Endpoint.create(), e2 = try Endpoint.create()
    let sig = try Signal.create()
    let id1 = try d.add(endpoint: e1, wake: { tally.withLock { $0.wakes += 1 } }) { got, m in
        tally.withLock { $0.seen1.append(got.tag) }
        m[0] = got.badge; m.count = 1
        try? Endpoint.reply(got.token, tag: got.tag + 100, &m)
    }
    try d.add(endpoint: e2) { got, m in
        tally.withLock { $0.seen2.append(got.tag) }
        m.count = 0
        try? Endpoint.reply(got.token, tag: got.tag + 200, &m)
    }
    try d.watch(signal: sig) { bits in tally.withLock { $0.bits |= bits }; return true }
    let start = Clock.monotonic()
    d.after(UInt64(start) + 20_000_000) { tally.withLock { $0.timer = true } }
    let r1 = e1.raw, r2 = e2.raw, rs = sig.raw
    var bad: UInt64 = 0
    let c1 = try Thread.spawn {
        for i in 0..<5 { let r = callOn(r1, tag: UInt64(10 + i)); tally.withLock { if r == UInt64(110 + i) { $0.answered += 1 } } }
        d.wake(id1)
    }
    let c2 = try Thread.spawn {
        for i in 0..<5 { let r = callOn(r2, tag: UInt64(20 + i)); tally.withLock { if r == UInt64(220 + i) { $0.answered += 1 } } }
        let s = Handle(raw: rs); try? Signal.raise(s, 2); try? Signal.raise(s, 4); _ = s.release()
    }
    // a watcher thread stops the dispatcher once everything has been seen
    let w = try Thread.spawn {
        while true {
            let done = tally.withLock { $0.answered == 10 && $0.bits == 6 && $0.wakes >= 1 && $0.timer }
            if done { d.stop(); return }
            pause()
        }
    }
    d.run()
    _ = consume c1; _ = consume c2; _ = consume w
    let (s1, s2, b, wk, tm, an) = tally.withLock { ($0.seen1, $0.seen2, $0.bits, $0.wakes, $0.timer, $0.answered) }
    if s1 != [10, 11, 12, 13, 14] { bad |= 1 }
    if s2 != [20, 21, 22, 23, 24] { bad |= 2 }
    if b != 6 { bad |= 4 }
    if wk < 1 { bad |= 8 }
    if !tm || Clock.monotonic() < start + 20_000_000 { bad |= 16 }
    if an != 10 { bad |= 32 }
    if bad != 0 { return 0x100 | bad }
    d.unwatch(id1)
    Log.write("athanor: dispatchtest: two endpoints, a signal, a wake and a timer served on one thread\n")
    _ = consume e1; _ = consume e2; _ = consume sig
    return try limits()
}

/// The room a desktop needs: 200 Memories held and mapped at once (a handle table of 1022 slots, a domain list of 248 mappings), 600 badge values live on
/// one endpoint, and a Memory told its size and flags.
func limits() throws(Status) -> UInt64 {
    final class Held { let h: Handle; init(_ h: consuming Handle) { self.h = h } }
    var mems: [Held] = []
    var addresses: [UInt64] = []
    var k = 0
    while k < 200 {
        let m = try Memory.create(pages: 1)
        addresses.append(try Memory.map(m, length: 4096, Prot.read | Prot.write))
        mems.append(Held(m)); k += 1
    }
    k = 0
    while k < 200 { store8(addresses[k], UInt64(k & 0xff)); k += 1 }
    k = 0
    while k < 200 { if load8(addresses[k]) != UInt64(k & 0xff) { return 0x200 } ; k += 1 }
    let ep = try Endpoint.create()
    var badges: [Held] = []
    k = 0
    while k < 600 { badges.append(Held(try Endpoint.badge(ep, value: UInt64(1000 + k)))); k += 1 }
    let r = sys(Call.memCreate, 2, 4, 8)
    guard r.status == 0 else { return 0x201 }
    let resizable = Handle(raw: r.r1)
    let info = try Memory.info(resizable)
    let plain = try Memory.info(mems[0].h)
    guard info.pages == 2, info.resizable, !info.paged, plain.pages == 1, !plain.resizable else { return 0x202 }
    Log.write("athanor: dispatchtest: 200 memories mapped, 600 badge values live, a Memory told its size and flags\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}

nonisolated(unsafe) var pauseWord: UInt64 = 0
/// Gives the core to whoever else waits for it: a wait on a word that cannot change, whose deadline is long past.
func pause() { _ = sys(Call.addrWait, address(of: &pauseWord), 0, 1, 0) }
