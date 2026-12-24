// [BM] dispatchtest: one IPCDispatcher thread serves two endpoints, a signal, a wake and a timer, while client threads call both endpoints.
// Checked: every call is answered in order per endpoint, the signal's bits arrive, the wake ran once or more, the timer fired at or after its time,
// and unwatching an endpoint then closing it ends cleanly. Then its servers: a pair's client attaches at its first call, goes on with its
// session when its channel moves to another client, and the connection ends with it; a hundred connections share the dispatcher's own
// endpoint, each capability good for more sessions; a server let go tells its client; and a badge of a session nobody handed over fails softly.
import EchoLib
import IPC
import Sys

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
    let served = try servers()
    if served != 0 { return served }
    return try limits()
}

typealias Client = TestIPC.EchoClient
typealias Server = TestIPC.EchoServer

func servers() throws(Status) -> UInt64 {
    let d = try IPCDispatcher()
    let ends = try Channel.create()
    let id = try d.add(Server(channel: ends.b, impl: EchoImpl())) { s throws(IPCError<Never>) in
        try TestIPC.EchoEventSender.sendTicked(7, label: "woken", on: s.connection)
    }
    var many: [UInt64] = []
    for _ in 0..<100 { many.append(try d.connect(d.serving(Server(impl: EchoImpl())), more: { d.serving(Server(impl: EchoImpl())) }).release()) }
    let result = Locked<UInt64>(1)
    let a = ends.a.release(), all = many
    let t = try Thread.spawn {
        let r = client(d, id: id, pair: a, many: all)
        result.withLock { $0 = r }
        d.stop()
    }
    try d.run()
    _ = consume t
    let r = result.withLock { $0 }
    d.removeAll()
    if r == 0 { Log.write("athanor: dispatchtest: 101 connections served: attached at the first call, handed over, ended with their clients\n") }
    return r == 0 ? 0 : 0x300 | r
}

/// The next event's number, 0 if there is none.
func ticked(_ c: inout Client) -> UInt32 {
    do throws(IPCError<Never>) {
        if case .ticked(let n, _) = try c.nextEvent() { return n }
    } catch {}
    return 0
}

/// Waits (as long as it takes) until the dispatcher has `n` entries.
func settle(_ d: IPCDispatcher, _ n: Int) { while d.count != n { pause() } }

func client(_ d: IPCDispatcher, id: UInt64, pair: UInt64, many: [UInt64]) -> UInt64 {
    // The dispatcher has the pair's server and endpoint, a hundred servers and their endpoint.
    guard d.count == 103 else { return 1 }
    // Unused, a client gives back the capability it was made with.
    let unused = Client(channel: Handle(raw: pair)).takeChannel()
    guard unused.raw == pair else { return 2 }
    d.wake(id)                                                                   // an event before the client attached waits for it
    var c = Client(channel: unused)
    guard (try? c.say("ab", times: 2)) == "abab" else { return 3 }
    guard ticked(&c) == 7 else { return 4 }
    guard (try? c.note(5, loud: false)) != nil else { return 5 }
    let badge = c.takeChannel()
    guard badge.raw != pair, let copy = try? badge.duplicate(Rights.call | Rights.grant) else { return 6 }
    var stranger = Client(channel: copy)                                         // the session's badge without the session
    do throws(IPCError<TestIPC.EchoError>) { _ = try stranger.say("x", times: 1); return 7 } catch {
        guard case .transport(.stale) = error else { return 8 }
    }
    _ = consume stranger
    var next = Client(channel: badge)                                            // the same session, with its server's state and events
    guard (try? next.noted()) == 5 else { return 9 }
    d.wake(id)
    guard ticked(&next) == 7 else { return 10 }
    _ = consume next
    settle(d, 101)
    // Each of the hundred: two sessions on one capability have a server each.
    var i = 0
    while i < many.count {
        let cap = Handle(raw: many[i])
        guard let again = try? cap.duplicate(Rights.call | Rights.grant) else { return 11 }
        var one = Client(channel: cap), two = Client(channel: again)
        guard (try? one.note(1, loud: true)) != nil, (try? two.noted()) == 0, (try? one.noted()) == 2 else { return 12 }
        i += 1
    }
    settle(d, 1)
    // A server let go: its client hears, whether it waits for an event or calls.
    let served = d.serving(Server(impl: EchoImpl()))
    guard let cap = try? d.connect(served) else { return 13 }
    var last = Client(channel: cap)
    guard (try? last.noted()) == 0 else { return 14 }
    d.unwatch(served.id)
    do throws(IPCError<Never>) { _ = try last.nextEvent(); return 15 } catch { guard case .transport(.revoked) = error else { return 16 } }
    guard (try? last.noted()) == nil else { return 17 }

    return unsteady(d)
}

/// Attaches with Memory a client could shrink under the service, or never supply: refused, and a plain one is taken after.
func unsteady(_ d: IPCDispatcher) -> UInt64 {
    do throws(Status) {
        let port = try Endpoint.create()
        for kind in 0..<3 {
            let r = kind == 0 ? sys(Call.memCreate, 9, 4, 9) : kind == 1 ? sys(Call.memCreate, 9, 8, 0, port.raw) : sys(Call.memCreate, 9, 0)
            guard r.status == 0 else { return 18 }
            let memory = Handle(raw: r.r1)
            // The same through a mapping of what another program gave: only the plain one, and no further than it goes.
            guard ((try? Mapping(shared: memory, length: 9 * 4096)) != nil) == (kind == 2) else { return 19 }
            guard (try? Mapping(shared: memory, length: 10 * 4096)) == nil else { return 20 }
            guard let cap = try? d.connect(d.serving(Server(impl: EchoImpl()))) else { return 21 }
            let signal = try Signal.create()
            let doorbell = try Doorbell.create(signal: signal, ring: 1, gone: 2)
            var m = Message()
            m[0] = 3; m[1] = 8192; m[2] = memory.raw; m[3] = doorbell.raw; m.count = 4; m.handleCount = 2
            let tag = try Endpoint.call(cap, tag: 1, &m)
            guard (tag == 0) == (kind == 2) else { return 22 }
            for i in 0..<m.handleCount { close(raw: m[m.count - m.handleCount + i]) }
            _ = consume memory; _ = consume doorbell; _ = consume signal; _ = consume cap           // all four held until the answer
        }
        Log.write("athanor: dispatchtest: memory its client could shrink or never supply was refused at the attach\n")
        return 0
    } catch { return 0x300 | UInt64(error.rawValue) }
}

/// The room a desktop needs: 200 Memories held and mapped at once (a handle table of 1022 slots), one of them mapped until the
/// domain has all its 2048 mappings, each reached and the slots had again once they go, 600 badge values live on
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
    var more: [UInt64] = []
    more.reserveCapacity(2048)
    while more.count < 2048, let a = try? Memory.map(mems[0].h, length: 4096, Prot.read | Prot.write) { more.append(a) }
    k = 0
    while k < more.count { store8(more[k], UInt64(k & 0xff)); if load8(addresses[0]) != UInt64(k & 0xff) { return 0x203 }; k += 1 }
    guard more.count > 1700, more.count < 1848 else { return 0x204 }                           // the 200, the program's own and these are all there are
    for a in more { try Memory.unmap(a, length: 4096) }
    try Memory.unmap(try Memory.map(mems[0].h, length: 4096, Prot.read), length: 4096)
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
