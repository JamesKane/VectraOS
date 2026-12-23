// SPDX-License-Identifier: BSD-3-Clause

import IPC
import Node
import Sys

/// Node natively, what system/node/tests check hosted: batches on a current
/// node (the first failure and its index, the operation limit, create, write,
/// read and remove), ctl leaves, a mount that takes the rest of a batch,
/// watches set by a batch, unions, and /srv's board. (Bulk rings are
/// ringtest's.)
enum NodeSuite {
    typealias Client = NodeIPC.NodeClient

    /// A service publishing a tree from a dispatcher thread of its own.
    final class Service: @unchecked Sendable {
        let dispatcher: IPCDispatcher
        let tree: NodeTree
        let commands = Locked(0)

        init() throws(Status) {
            dispatcher = try IPCDispatcher()
            tree = NodeTree(dispatcher: dispatcher)
            tree.text("status", read: { "running\n" })
            let commands = self.commands
            tree.text("ctl", read: { "" }, write: { (command: String) throws(NodeError) in
                guard command.utf8.starts(with: "set ".utf8) else { throw .invalid }
                commands.withLock { $0 += 1 }
            })
            tree.file("data/hello", Array("hello, world".utf8))
            tree.directory("box", allowsCreate: true)
            let d = dispatcher
            _ = try Thread.spawn { d.run() }
        }

        /// A channel served at the node at `path` (the root if empty).
        func channel(at path: String = "") throws(Status) -> Handle {
            let ends = try dispatcher.pair()
            try tree.serve(ends.b, at: path.utf8.isEmpty ? tree.root : tree.node(path)!)
            return ends.a
        }

        func connect() throws(Status) -> Client { Client(channel: try channel()) }
    }

    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// The NodeError a call threw, if it threw one.
    static func remote(_ body: () throws(Client.Failure) -> Void) -> NodeError? {
        do throws(Client.Failure) { try body() } catch {
            if case .remote(let e) = error { return e }
        }
        return nil
    }

    static func run() {
        do throws(Status) {
            try batches()
            try leaves()
            try mounts()
            try watches()
            try unions()
            try board()
        } catch { check(Int64(error.rawValue), is: 0, "Node's services") }
        print("swift: node passed")
    }

    static func batches() throws(Status) {
        let s = try Service()
        var root = try s.connect()
        do throws(IPCError<Never>) {
            var reply = try root.batch([.walk(names: ["data", "hello"]), .stat(fields: NodeIPC.Fields.size),
                                        .read(offset: 7, max: 100)], open: true)
            check(reply.failure == nil && reply.results.count == 3, "walk, stat and read in one call")
            if case .walked(let qids) = reply.results[0], case .stat(let stat) = reply.results[1], case .data(let data) = reply.results[2] {
                check(qids.count == 2 && stat.size == 12 && data == Array("world".utf8), "their results")
            } else { check(false, "their results") }
            if let node = reply.node.take() {
                var hello = Client(channel: node)
                check((try? hello.readAll()) == Array("hello, world".utf8), "the channel the batch opened")
            } else { check(false, "the channel the batch opened") }

            reply = try root.batch([.walk(names: ["data"]), .stat(fields: 0), .walk(names: ["nope"]), .stat(fields: 0)], open: true)
            let none = reply.node == nil
            check(reply.results.count == 2 && reply.failure?.index == 2 && reply.failure?.error == .notFound && none,
                  "a batch stops at its first failure, with what came before")

            reply = try root.batch(Array(repeating: .stat(fields: 0), count: NodeIPC.maxOps + 1), open: false)
            check(reply.results.isEmpty && reply.failure?.error == .tooManyOps, "too many operations are refused")

            reply = try root.batch([.walk(names: ["box"]), .create(name: "made", kind: .file), .write(offset: 0, data: [7]),
                                    .read(offset: 0, max: 8), .remove, .stat(fields: 0)], open: false)
            check(reply.results.count == 5 && reply.results[3] == .data([7]) && reply.failure?.index == 5,
                  "create moves the current node, and remove leaves it")
        } catch { check(false, "a batch's call") }
        check((try? root.stat(fields: 0))?.qid.path == 1, "the channel stays at its node")
        check(remote { () throws(Client.Failure) in _ = try root.walk("data/hello/x") } == .notDirectory, "no walking through a file")
    }

    static func leaves() throws(Status) {
        let s = try Service()
        var root = try s.connect()
        check((try? root.writeText("set level 3", "ctl")) != nil && s.commands.withLock { $0 } == 1, "a ctl command is heard once")
        check(remote { () throws(Client.Failure) in try root.writeText("explode", "ctl") } == .invalid, "a bad command's error")
        check(remote { () throws(Client.Failure) in _ = try root.write("data/hello", offset: 0, [1]) } == .unsupported, "a read-only file")
    }

    static func mounts() throws(Status) {
        let outer = try Service(), inner = try Service()
        outer.tree.mount("mnt", try inner.channel())
        var root = try outer.connect()
        do throws(IPCError<Never>) {
            let reply = try root.batch([.walk(names: ["mnt", "data", "hello"]), .read(offset: 0, max: 5)], open: false)
            check(reply.failure == nil && reply.results.count == 2 && reply.results[1] == .data(Array("hello".utf8)),
                  "a batch goes on in the service mounted")
            if case .walked(let qids)? = reply.results.first { check(qids.count == 3, "its walk counts both services' steps") } else {
                check(false, "its walk counts both services' steps")
            }
            let failed = try root.batch([.walk(names: ["mnt"]), .stat(fields: 0), .walk(names: ["nope"])], open: false)
            check(failed.results.count == 2 && failed.failure?.index == 2, "a failure there counts from the batch's start")
        } catch { check(false, "a batch through a mount") }
    }

    static func watches() throws(Status) {
        let s = try Service()
        var watcher = try s.connect(), maker = try s.connect()
        var box: UInt64 = 0
        if let done = try? watcher.run([.walk(names: ["box"]), .watch(since: 0)]), case .walked(let qids) = done.results[0] {
            box = qids[0].path
        }
        check(box != 0, "a watch set by a batch")
        _ = try? maker.create("note", kind: .file, in: "box")
        if case .changed(let change)? = try? watcher.nextEvent(deadline: Clock.monotonic() + 5_000_000_000) {
            check(change.kind == .created && change.node == box && same(change.name, "note"), "its change names its node")
        } else { check(false, "its change names its node") }
    }

    static func unions() throws(Status) {
        let a = try Service(), b = try Service()
        let ns = Namespace()
        let toA = try a.channel(), toB = try b.channel(), aBox = try a.channel(at: "box")
        do throws(NamespaceError) {
            try ns.mount(toA, at: "/svc/a")
            let names = try ns.list("/svc")
            check(names.count == 1 && same(names[0].name, "a"), "a mount point shows as a directory")
            // b's root first, then a's box, marked for creating.
            try ns.mount(toB, at: "/u")
            try ns.mount(aBox, at: "/u", .after, create: true)
            check(try ns.list("/u").count == 4, "a union's listings merged")
            _ = try ns.create("/u/made", kind: .file)
            check(a.tree.node("box/made") != nil && b.tree.node("made") == nil, "create goes to the member marked")
            check((try? ns.open("/u/nope")) == nil, "a name no member has")
        } catch { check(false, "a union") }
    }

    static func board() throws(Status) {
        let d = try IPCDispatcher()
        let srv = SrvBoard(dispatcher: d)
        _ = try Thread.spawn { d.run() }
        let service = try Service()
        let posting = try d.pair(), reading = try d.pair()
        try srv.serveBoard(posting.b)
        try srv.serveNode(reading.b)
        var poster = SrvIPC.BoardClient(channel: posting.a)
        check((try? poster.post("svc", try service.channel())) != nil, "a node posted at /srv")
        var board = Client(channel: reading.a)
        check((try? board.readText("svc/status")).map { same($0, "running\n") } ?? false, "a walk there goes to it")
        check((try? poster.withdraw("svc")) != nil && srv.tree.node("svc") == nil, "and it is withdrawn")
        d.stop()
    }
}
