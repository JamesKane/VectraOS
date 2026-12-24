// SPDX-License-Identifier: BSD-3-Clause

import IPC
import Sys

/// IPC natively, what system/ipc/tests check hosted, over the same library
/// (system/ipc/tests/echo): an error, one-way requests in order, an event
/// queued behind a reply, optionals, structs that carry handles, unions, a
/// protocol composed of another, a method the server doesn't have, wakes
/// coalesced, and more servers on a dispatcher than a Wait_Set watches.
enum IPCSuite {
    static func same(_ a: String?, _ b: String) -> Bool { a.map { $0.utf8.elementsEqual(b.utf8) } ?? false }
    static func soon() -> Int64 { Clock.monotonic() + 5_000_000_000 }

    static func run() {
        do throws(Status) {
            let d = try IPCDispatcher()
            _ = try Thread.spawn { d.run() }
            try calls(d)
            try structs(d)
            try composition(d)
            try many(d)
            d.stop()
            try wakes()
        } catch { check(Int64(error.rawValue), is: 0, "IPC's servers") }
        print("swift: ipc passed")
    }

    /// An Echo server on `d`, whose wake sends an event, and its client.
    static func echo(_ d: IPCDispatcher) throws(Status) -> Handle {
        var id: UInt64 = 0
        return try echo(d, id: &id)
    }

    static func echo(_ d: IPCDispatcher, id: inout UInt64) throws(Status) -> Handle {
        let ends = try d.pair()
        id = try d.add(TestIPC.EchoServer(channel: ends.b, impl: EchoImpl())) {
            (s: inout TestIPC.EchoServer<EchoImpl>) throws(IPCError<Never>) in try s.sendTicked(7, label: "first")
        }
        return ends.a
    }

    static func calls(_ d: IPCDispatcher) throws(Status) {
        var id: UInt64 = 0
        var client = TestIPC.EchoClient(channel: try echo(d, id: &id))
        check(same(try? client.say("hi", times: 3), "hihihi"), "a call")
        var remote: EchoError?
        do throws(IPCError<EchoError>) { _ = try client.say("long", times: 100) } catch {
            if case .remote(let e) = error { remote = e }
        }
        check(remote == .tooLong, "the method's own error")
        var sent = true
        for n in 1...40 as ClosedRange<UInt64> where (try? client.note(n, loud: false)) == nil { sent = false }
        check(sent && (try? client.noted()) == 820, "forty one-way requests, served in order before the call after them")
        d.wake(id)
        check((try? client.noted()) == 820, "a call with an event on its way")
        if case .ticked(let n, let label)? = try? client.nextEvent(deadline: soon()) {
            check(n == 7 && same(label, "first"), "the event a wake sent")
        } else { check(false, "the event a wake sent") }
    }

    /// Whether raising `a` is seen on `b`: they are one Signal.
    static func one(_ a: borrowing Handle, _ b: borrowing Handle) -> Bool {
        guard (try? Signal.raise(a, 4)) != nil else { return false }
        return (try? Signal.wait(b, mask: 4, deadline: 1)) != nil
    }

    static func structs(_ d: IPCDispatcher) throws(Status) {
        var client = TestIPC.EchoClient(channel: try echo(d))
        let sample = TestIPC.Shaped(shape: .triangle, at: TestIPC.Point(x: -3, y: 4), label: "tri", tags: ["a", "", "ccc"],
                                    path: [TestIPC.Point(x: 1, y: 2), TestIPC.Point(x: Int32.min, y: Int32.max)], weight: 513,
                                    data: [0, 255, 7], flag: true)
        let many = try? client.many([sample], nested: [[1, 2, 3], [], [10]], maybe: [TestIPC.Point(x: 9, y: 9)])
        check(many?.count == 5 && many?[1].weight == 6 && many?[2].weight == 0 && many?[3].weight == 10, "vectors of vectors")
        check((try? client.many([], nested: [], maybe: nil))?.isEmpty == true, "empty ones")

        let present = try Signal.create()
        do throws(IPCError<Never>) {
            let returned = try client.optionals("t", bytes: [], point: TestIPC.Point(x: 1, y: 1), handle: present)
            let came = returned != nil
            check(came, "an optional handle comes back")
            let none = try client.optionals(nil, bytes: [1], point: nil, handle: nil)
            let absent = none == nil
            check(absent, "absent optionals")
        } catch { check(false, "optionals") }

        // A struct with two handles: they come back swapped.
        let a = try Signal.create(), b = try Signal.create()
        let rights = Rights.raise | Rights.wait | Rights.grant
        let a2 = try a.duplicate(rights), b2 = try b.duplicate(rights)
        if let back = try? client.carry(TestIPC.Carried(name: "box", handle: a2, spare: b2, inner: sample)) {
            check(same(back.name, "box!") && back.inner?.weight == 513, "a struct that carries handles")
            check(one(back.handle, b), "its handles come back swapped")
        } else { check(false, "a struct that carries handles") }
        _ = consume a

        let drawing = TestIPC.Drawing(name: "d", first: .move(TestIPC.Point(x: 1, y: 2)),
                                      rest: [.label(text: "hi", at: TestIPC.Point(x: 3, y: 4), size: 12),
                                             .path([TestIPC.Point(x: 5, y: 6)], closed: true), .shaped(sample), .clear])
        guard let steps = try? client.draw(drawing, last: .style(.square)), steps.count == 6 else { return check(false, "unions") }
        var ok = true
        if case .move(let p) = steps[0], p == TestIPC.Point(x: 1, y: 2) {} else { ok = false }
        if case .label(let text, let at, let size) = steps[1], same(text, "hi"), at.x == 3, size == 12 {} else { ok = false }
        if case .path(let points, let closed) = steps[2], points == [TestIPC.Point(x: 5, y: 6)], closed {} else { ok = false }
        if case .shaped(let s) = steps[3], s.weight == 513, same(s.tags[2], "ccc") {} else { ok = false }
        if case .clear = steps[4] {} else { ok = false }
        if case .style(.square) = steps[5] {} else { ok = false }
        check(ok, "unions in a struct, a vector and an optional")
    }

    static func composition(_ d: IPCDispatcher) throws(Status) {
        let ends = try d.pair()
        let id = try d.add(TestIPC.LoudServer(channel: ends.b, impl: LoudImpl())) {
            (s: inout TestIPC.LoudServer<LoudImpl>) throws(IPCError<Never>) in
            try TestIPC.EchoEventSender.sendTicked(1, label: "composed", on: s.connection)
            try s.sendShouted("hey")
        }
        var loud = TestIPC.LoudClient(channel: ends.a)
        check(same(try? loud.shout("quiet"), "QUIET"), "a composed protocol's own method")
        d.wake(id)
        if case .echo(.ticked(let n, let label))? = try? loud.nextEvent(deadline: soon()) {
            check(n == 1 && same(label, "composed"), "the event of the protocol within, wrapped")
        } else { check(false, "the event of the protocol within, wrapped") }
        if case .shouted(let text)? = try? loud.nextEvent(deadline: soon()) { check(same(text, "hey"), "its own event") } else {
            check(false, "its own event")
        }
        check(same(try? loud.say("ab", times: 2), "abab"), "the method of the protocol within")
        var within = TestIPC.EchoClient(connection: loud.takeConnection())
        check(same(try? within.say("x", times: 3), "xxx"), "a client of the protocol within, on its channel")

        // An Echo server refuses Loud's own methods, and goes on.
        var refused = TestIPC.LoudClient(channel: try echo(d))
        var status: Status?
        do throws(IPCError<Never>) { _ = try refused.shout("no") } catch { if case .transport(let s) = error { status = s } }
        check(status == .unsupported, "a method the server doesn't have")
        check(same(try? refused.say("y", times: 1), "y"), "and it serves those it has")
    }

    /// More servers than a Wait_Set watches (63): a one-way request to each, then a call to each.
    static func many(_ d: IPCDispatcher) throws(Status) {
        var clients: [IPCHeld] = []
        for i in 0..<70 {
            let c = IPCHeld(TestIPC.EchoClient(channel: try echo(d)))
            try? c.client.note(UInt64(i), loud: true)
            clients.append(c)
        }
        var answered = 0
        for i in 0..<70 where (try? clients[i].client.noted()) == UInt64(2 * i) { answered += 1 }
        check(answered == 70, "seventy servers on one dispatcher, each answers")
    }

    /// Wakes asked for before the dispatcher runs are one; one asked for after it ran runs again.
    static func wakes() throws(Status) {
        let d = try IPCDispatcher()
        let ends = try d.pair()
        let woken = Locked(0), ran = try Signal.create()
        let ranRaw = ran.raw
        let id = try d.add(TestIPC.EchoServer(channel: ends.b, impl: EchoImpl())) {
            (_: inout TestIPC.EchoServer<EchoImpl>) throws(IPCError<Never>) in
            woken.withLock { $0 += 1 }
            _ = sys(Call.signalRaise, ranRaw, 1)
        }
        for _ in 0..<10_000 { d.wake(id) }
        _ = try Thread.spawn { d.run() }
        _ = try? Signal.wait(ran, mask: 1, deadline: UInt64(soon()))
        // A call after it: whatever else was queued ran before its answer.
        var client = TestIPC.EchoClient(channel: ends.a)
        check((try? client.noted()) == 0 && woken.withLock { $0 } == 1, "ten thousand wakes before a run are one")
        d.wake(id)
        _ = try? Signal.wait(ran, mask: 1, deadline: UInt64(soon()))
        check(woken.withLock { $0 } == 2, "one asked for after it ran, runs")
        d.stop()
    }
}

/// A client an array can hold.
final class IPCHeld {
    var client: TestIPC.EchoClient
    init(_ client: consuming TestIPC.EchoClient) { self.client = client }
}
