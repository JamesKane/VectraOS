// SPDX-License-Identifier: BSD-3-Clause

// A part of a service's tree that it can't serve yet: a service that has
// answered may say so in its `status`, whose first line is then `PART
// locked` (fs(4)'s `volume locked`, until the passphrase comes). An open
// below such a part waits for as long as that takes, so what mounts it is
// started with the mount as it is, and waits at its first use of it.

import IPC
import Node
import Sys

extension Launcher {
  /// Whether `export`'s service says the part of its tree `names` starts
  /// with is locked.
  func isLocked(_ export: Export, _ names: [String]) -> Bool {
    guard let part = names.first, let channel = try? export.open(["status"]) else { return false }
    var status = NodeIPC.NodeClient(channel: channel)
    bound(&status)
    guard let text = try? status.readText("") else { return false }
    let said = Array(text.utf8), wanted = Array(part.utf8) + Array(" locked".utf8)
    guard said.starts(with: wanted) else { return false }
    return said.count == wanted.count || said[wanted.count] == 0x0A || said[wanted.count] == 0x2C
  }

  /// Points `tree`'s node `name` at `names` of `target`'s instance: at once,
  /// or, while that is locked, at a channel whose calls wait until it opens.
  func point(_ tree: NodeTree, _ name: String, at names: [String], of target: Service,
             _ export: Export) throws(NodeIPC.NodeClient.Failure) {
    guard isLocked(export, names) else {
      tree.mount(name, try export.open(names), removeWhenGone: false)
      return
    }
    let root = try export.open([])
    var end: RawHandle = 0
    do throws(Status) {
      let ends = try dispatcher.pair()
      tree.mount(name, ends.a, removeWhenGone: false)
      end = ends.b.release()
    } catch {
      throw .transport(error)
    }
    let raw = (root: root.release(), end: end)
    let path = names.joined(separator: "/")
    let waiter = try? Worker { [self] in
      // Its own client, with no bound.
      var client = NodeIPC.NodeClient(channel: Handle(raw: raw.root))
      guard let first = try? client.open(path).takeChannel(), let next = try? client.open(path).takeChannel() else {
        // The service ended first: what waits hears that.
        refuse(raw.end)
        return
      }
      // What waits goes on through a tree that leads there; what comes from now on goes straight.
      let relay = NodeTree(dispatcher: dispatcher)
      let node = relay.mount("at", first, removeWhenGone: false)
      try? relay.serve(Handle(raw: raw.end), at: node)
      if locked({ target.export === export }) { tree.mount(name, next, removeWhenGone: false) }
    }
    if waiter == nil {
      close(raw: raw.root)
      refuse(raw.end)
    }
  }

  /// Closes a pair's serving end, and tells who waits on it.
  func refuse(_ end: RawHandle) {
#if hasFeature(Embedded)
    dispatcher.refuse(Handle(raw: end))
#else
    close(raw: end)
#endif
  }

  /// Calls `body` once `path` of the running service `name` can be opened: here, or, while it is locked, on a
  /// thread of its own.
  public func whenOpen(_ name: String, _ path: String, _ body: @escaping @Sendable () -> Void) {
    guard let s = service(name), let export = locked({ s.export }) else { return }
    guard isLocked(export, NodeIPC.names(path)) else { return body() }
    guard let root = try? export.open([]) else { return }
    let raw = root.release()
    let waiter = try? Worker {
      var client = NodeIPC.NodeClient(channel: Handle(raw: raw))
      guard (try? client.open(path)) != nil else { return }
      body()
    }
    if waiter == nil { close(raw: raw) }
  }
}
