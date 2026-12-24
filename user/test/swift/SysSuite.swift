// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import IPC
import Node
import Sys

/// What `systest serve` exports, for the suite in another process.
enum SysPeer {
    final class Said: @unchecked Sendable { var text = "nothing" }

    static func serve() throws(Status) -> Never {
        guard let export = Startup.current.export() else { throw .badHandle }
        let dispatcher = try IPCDispatcher()
        let tree = NodeTree(dispatcher: dispatcher)
        let said = Said()
        tree.text("say", read: { said.text }, write: { (text: String) throws(NodeError) in said.text = text })
        tree.file("big", [UInt8](repeating: 0x42, count: 40_000))
        try tree.serve(export)
        dispatcher.run()
        Process.exit(code: 1)
    }
}

/// Sys over the floor: the startup block as the floor keeps it, the heap and
/// threads both use, waiting, calls between threads, and a Node tree in this
/// process and in another.
enum SysSuite {
    static func run() {
        startup()
        strings()
        threads()
        do throws(Status) { try calls() } catch { check(Int64(error.rawValue), is: 0, "calls between threads") }
        do throws(Status) { try tree() } catch { check(Int64(error.rawValue), is: 0, "a tree of its own") }
        do throws(Status) { try timers() } catch { check(Int64(error.rawValue), is: 0, "a dispatcher's timers") }
        peer()
        print("swift: sys passed")
    }

    static func startup() {
        let start = Startup.current
        check(start.args.count == 2 && start.args[0] == "sys-suite" && start.args[1] == "suite", "the manifest's arguments")
        check(Process.epoch == 1, "a first start")
        check(Process.own == td_runtime_domain && Process.sched == td_runtime_sched, "the floor's Domain and SchedContext")
        check(start.take(HandleType.domainSelf) == nil && start.take(HandleType.epoch) == nil, "the floor's own aren't handed out")
        check(start.names.contains { $0 == "/peer" }, "the mount's name")
        let mounts = start.infos.filter { $0 & 0xFF == HandleType.nsDir }
        check(mounts.count == start.names.count, "a handle for each mount")
        check(unsafe getenv("PATH") == nil && start.environment.isEmpty, "no environment")
    }

    /// What needs the Unicode tables and the hasher's seed.
    static func strings() {
        let composed = "caf\u{E9}", apart = "cafe\u{301}"
        check(composed == apart, "canonical equivalence")
        check("ABC".lowercased() == "abc", "case")
        var words: [String: Int] = [:]
        for i in 0..<100 { words["w\(i)"] = i }
        check(words.count == 100 && words["w63"] == 63, "a dictionary")
    }

    static func threads() {
        let total = Locked(0), turns = 200, count = 8
        let done = try? Signal.create()
        guard let done else { return check(false, "a signal") }
        let raw = done.raw
        for i in 0..<count {
            let thread = try? Thread.spawn {
                var mine: [[UInt8]] = []
                for t in 0..<turns {
                    mine.append([UInt8](repeating: UInt8(i), count: 100 + t))  // the heap, from every thread
                    total.withLock { $0 += 1 }
                }
                for block in mine where block.contains(where: { $0 != UInt8(i) }) { total.withLock { $0 = -1_000_000 } }
                _ = sys(Call.signalRaise, raw, 1 << UInt64(i))
            }
            check(thread != nil, "a thread")
        }
        var seen: UInt64 = 0
        while seen != 0xFF { seen |= (try? Signal.wait(done, mask: 0xFF)) ?? 0 }
        check(Int64(total.withLock { $0 }), is: Int64(count * turns), "every turn counted")
        _ = consume done
    }

    /// A call to a thread that serves an endpoint, and its end when the
    /// last badge closes.
    static func calls() throws(Status) {
        let endpoint = try Endpoint.create()
        let caller = try Endpoint.badge(endpoint, value: 1)
        let end = endpoint.release()
        let served = Locked(0)
        let gone = try Signal.create()
        let goneRaw = gone.raw
        _ = try Thread.spawn {
            let endpoint = Handle(raw: end)
            var m = Message()
            while let call = try? Endpoint.receive(endpoint, into: &m) {
                if call.fromKernel { break }
                m[0] += 1
                m.count = 1
                served.withLock { $0 += 1 }
                try? Endpoint.reply(call.token, tag: call.tag + 1, &m)
            }
            _ = sys(Call.signalRaise, goneRaw, 1)
        }
        for i in 0..<100 {
            var m = Message()
            m[0] = UInt64(i)
            m.count = 1
            let tag = try Endpoint.call(caller, tag: 7, &m)
            check(tag == 8 && m.count == 1 && m[0] == UInt64(i + 1), "a call and its answer")
        }
        check(served.withLock { $0 } == 100, "every call served")
        _ = consume caller
        _ = try Signal.wait(gone, mask: 1)
        check(served.withLock { $0 } == 100, "the server heard its last client go")
    }

    /// A tree served by a thread of this process, through a namespace.
    static func tree() throws(Status) {
        let dispatcher = try IPCDispatcher()
        let tree = NodeTree(dispatcher: dispatcher)
        let said = SysPeer.Said()
        tree.text("a/say", read: { said.text }, write: { (text: String) throws(NodeError) in said.text = text })
        let ends = try dispatcher.pair()
        try tree.serve(ends.b)
        _ = try Thread.spawn { dispatcher.run() }
        let ns = Namespace()
        check((try? ns.mount(ends.a, at: "/here")) != nil, "a mount")
        check(ns.readText("/here/a/say") == "nothing", "a read")
        check(ns.writeText("/here/a/say", "something") && ns.readText("/here/a/say") == "something", "a write")
        check(ns.readText("/here/b") == nil, "a name that isn't there")
        // A connection nothing serves yet: its client waits until something does, or it is refused.
        for served in [true, false] {
            let later = try dispatcher.pair()
            let there = Namespace()
            check((try? there.mount(later.a, at: "/later")) != nil, "a mount of what isn't served yet")
            let heard = Locked<String?>("waiting")
            let done = try Signal.create()
            let doneRaw = done.raw
            _ = try Thread.spawn {
                let text = there.readText("/later/a/say")
                heard.withLock { $0 = text }
                _ = sys(Call.signalRaise, doneRaw, 1)
            }
            sleep(until: Clock.monotonic() + 50_000_000)
            check(heard.withLock { $0 } == "waiting", "its client waits")
            if served { try tree.serve(later.b) } else { dispatcher.refuse(later.b) }
            _ = try Signal.wait(done, mask: 1)
            check(heard.withLock { $0 } == (served ? "something" : nil), served ? "and is answered once it is served" : "and hears it refused")
        }
    }

    /// Timers that are due when they are added, from another thread than the dispatcher's: its wait is a poll when it sees one before the
    /// bell for it, which must not end it. Each round waits for its body, so the dispatcher is about to sleep when the next one is added.
    static func timers() throws(Status) {
        let rounds = 8_000
        let dispatcher = try IPCDispatcher()
        let tree = NodeTree(dispatcher: dispatcher)
        tree.text("here", read: { "yes" })
        let ran = try Signal.create(), answered = try Signal.create()
        let ranRaw = ran.raw, answeredRaw = answered.raw
        _ = try Thread.spawn { dispatcher.run() }
        let started = Clock.monotonic()
        var lost = -1
        for i in 0..<rounds {
            dispatcher.after(1) { _ = sys(Call.signalRaise, ranRaw, 1) }
            do throws(Status) { _ = try Signal.wait(ran, mask: 1, deadline: UInt64(Clock.monotonic() + 5_000_000_000)) } catch {
                lost = i
                break
            }
        }
        if lost >= 0 { print("swift: a dispatcher ended at a timer already due, in round \(lost)") }
        check(lost < 0, "a dispatcher goes on past timers already due")
        print("swift: \(rounds) timers already due in \((Clock.monotonic() - started) / 1_000_000) ms")
        let ends = try dispatcher.pair()
        try tree.serve(ends.b)
        let ns = Namespace()
        check((try? ns.mount(ends.a, at: "/after")) != nil, "a mount after them")
        _ = try Thread.spawn {
            if ns.readText("/after/here") == "yes" { _ = sys(Call.signalRaise, answeredRaw, 1) }
        }
        let heard = (try? Signal.wait(answered, mask: 1, deadline: UInt64(Clock.monotonic() + 5_000_000_000))) != nil
        check(heard, "and answers a call")
        dispatcher.stop()
    }

    /// The other service's tree, through the namespace the launcher gave.
    static func peer() {
        guard let ns = Namespace.process else { return check(false, "the process's namespace") }
        check(ns.writeText("/peer/say", "hello") && ns.readText("/peer/say") == "hello", "a write and a read there")
        guard let entries = try? ns.list("/peer") else { return check(false, "a listing") }
        check(Int64(entries.count), is: 2, "its two files")
        guard var file = try? ns.open("/peer/big"), let bytes = try? file.read(offset: 0, max: 32_768) else { return check(false, "a big read") }
        check(bytes.count == 32_768 && !bytes.contains { $0 != 0x42 }, "all of it")
    }
}
