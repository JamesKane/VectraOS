// [BM] flaky: a fixture service for the launcher's restart. It serves `epoch` (which start of the service this is) and a `die` file whose write
// ends the program with code 1 once the write has been answered, so the launcher restarts it (restart on-failure).
import Sys
import IPC
import Node

nonisolated(unsafe) var dying = false

func run(_ started: Startup) throws {
  guard let endpoint = started.take(HandleType.user0) else { throw Status.invalid }
  let tree = Tree()
  let view = tree.makeView()
  let epoch = Process.epoch
  _ = view.text("epoch", read: { "\(epoch)\n" })
  _ = view.text("die", read: { "" }, write: { _ throws(NodeError) in
    _ = try? Thread.spawn { sleep(until: Clock.monotonic() + 50_000_000); Process.exit(code: 1) }.release()
  })
  ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session, node: node) } }
  ipcOnAttach = { session, node in tree.sessionAttached(session, node: node) }
  let service = IPCService(endpoint: endpoint, rootNode: view.base.id)
  var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
  server.connection.deferral = tree.deferral
  ipcAfterServe = { tree.commitWaits() }
  try service.serve(&server)
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do {
    let started = try Startup.run(at: startup)
    try run(started)
  } catch { Process.exit(code: 0xe001) }
  Process.exit(code: 0)
}
