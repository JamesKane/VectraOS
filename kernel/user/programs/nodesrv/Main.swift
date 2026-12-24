// [BM] nodesrv: a served tree (Node over a NodeTree): /svc/status, /svc/big (40000 bytes) and /etc/motd. Its endpoint arrives as its startup's user0.
import IPC
import Node

/// What the tree's closures share; all run on the dispatcher's thread.
final class Shared: @unchecked Sendable {
    var value = "idle"
    var ctl: TreeNode? = nil, changing: TreeNode? = nil, pipe: TreeNode? = nil
    var bytes: [UInt8] = []
    /// Reads that found the pipe empty, and times `state` was looked at: a client that waits for one of them knows a read is held.
    var waiting = 0, looked = 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do throws(Status) {
        let started = try Startup.run(at: startup)
        guard let endpoint = started.take(HandleType.user0) else { throw Status.invalid }
        let dispatcher = try IPCDispatcher()
        let tree = NodeTree(dispatcher: dispatcher)
        if started.args.count > 1 {
            let name = started.args[1]
            tree.text("status", read: { name + ": ok\n" })
        }
        let state = Shared()
        tree.file("svc/status", Array("status: ok\n".utf8))
        tree.file("svc/big", [UInt8](repeating: 0x42, count: 40_000))
        tree.file("etc/motd", Array("welcome\n".utf8))
        state.ctl = tree.text("svc/ctl", read: { state.value + "\n" }, write: { (text: String) throws(NodeError) in
            if text.utf8.count > 16 { throw .invalid }
            state.value = text
            if let n = state.ctl { tree.touch(n) }
            if let n = state.changing { tree.ready(n) }
        })
        state.changing = tree.changing("svc/state", { state.looked += 1; return state.value + "\n" })
        tree.text("svc/sessions", read: { String(dispatcher.count) + "\n" })
        tree.text("svc/waiting", read: { String(state.waiting) + "\n" })
        tree.text("svc/looked", read: { String(state.looked) + "\n" })
        state.pipe = tree.stream("svc/pipe", NodeStream(take: { max in
            if state.bytes.isEmpty { state.waiting += 1; return nil }
            let n = Array(state.bytes.prefix(max)); state.bytes.removeFirst(n.count); return n
        }, write: { (data: [UInt8]) throws(NodeError) -> UInt32? in
            state.bytes += data
            if let n = state.pipe { tree.ready(n) }
            return UInt32(data.count)
        }))
        tree.directory("tmp", allowsCreate: true)
        let page = try Memory.create(pages: 1)
        let at = try Memory.map(page, length: 4096, Prot.read | Prot.write)
        var k: UInt64 = 0
        for b in "memory node".utf8 { store8(at + k, UInt64(b)); k += 1 }
        try Memory.unmap(at, length: 4096)
        tree.memory("etc/blob", page, size: 11, executable: false)
        // A service node: what opens it is served a tree of its own.
        let own = NodeTree(dispatcher: dispatcher)
        own.file("name", Array("self\n".utf8))
        tree.service("svc/self") { (end: consuming Handle) throws(Status) in try own.serve(end) }
        try tree.serve(endpoint)
        Log.write("athanor: nodesrv: serving\n")
        dispatcher.run()
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
