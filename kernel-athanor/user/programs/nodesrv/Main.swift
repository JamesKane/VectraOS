// [BM] nodesrv: a served tree (Node over a Tree): /svc/status, /svc/big (40000 bytes) and /etc/motd. Its endpoint arrives as its startup's user0.
import IPC
import Node

func text(_ s: String) -> [UInt8] { Array(s.utf8) }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do throws(Status) {
        var started = try Startup.run(at: startup)
        guard let endpoint = started.take(HandleType.user0) else { throw Status.invalid }
        let tree = Tree()
        if started.args.count > 1 {
            let name = started.args[1]
            tree.file("status", in: tree.root) { text(name + ": ok\n") }
        }
        let svc = tree.directory("svc", in: tree.root)
        tree.file("status", in: svc) { text("status: ok\n") }
        tree.file("big", in: svc) { [UInt8](repeating: 0x42, count: 40_000) }
        let etc = tree.directory("etc", in: tree.root)
        tree.file("motd", in: etc) { text("welcome\n") }
        final class Box { var value = "idle" }
        let state = Box()
        tree.text("ctl", in: svc, read: { text(state.value + "\n") }, write: { _, d in
            if d.count > 16 { return .invalid }
            state.value = String(decoding: d, as: UTF8.self); return nil
        })
        let tmp = tree.directory("tmp", in: tree.root)
        tmp.creatable = true
        let page = try Memory.create(pages: 1)
        let at = try Memory.map(page, length: 4096, Prot.read | Prot.write)
        var k: UInt64 = 0
        for b in "memory node".utf8 { store8(at + k, UInt64(b)); k += 1 }
        try Memory.unmap(at, length: 4096)
        tree.memory("blob", in: etc, handle: page, size: 11)
        tree.service("self", in: svc)
        ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session) } }
        let service = IPCService(endpoint: endpoint, rootNode: 0)
        var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
        Log.write("athanor: nodesrv: serving\n")
        try service.serve(&server)
    } catch { Process.exit(0xe000 | UInt64(error.rawValue)) }
}
