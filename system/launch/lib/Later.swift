// SPDX-License-Identifier: BSD-3-Clause

// A part of a service's tree that it can't serve yet: a service that has
// answered may say so in its `status`, whose first line is then `PART
// locked` (fs(4)'s `volume locked`, until the passphrase comes). An open
// below such a part waits for as long as that takes, so what mounts it is
// started with the mount as it is, and waits at its first use of it. A
// service that waits so before it answers would hold up those that mount
// it: they are given that mount in the same way.

import IPC
import Node
import Sys

/// A mount given out before what it leads to can be opened: `subpath` of
/// `service`, at `name` of the forwarders `tree`; `end` serves who waits.
struct Later: Sendable {
  let service: String
  let tree: NodeTree
  let name: String
  let subpath: [String]
  let end: RawHandle
}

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

  /// Whether `name` may take as long to answer as a locked part of another service takes to open: its instance has mounts of one, or it can't
  /// start before such a service answers.
  func isHeld(_ name: String) -> Bool {
    let (waits, uses) = locked { () -> (Bool, [String]) in
      if let s = services.first(where: { NodeIPC.same($0.manifest.service, name) }) {
        return (!s.lockedOn.isEmpty && s.export?.answered != true && (s.instance != nil || s.starting), [])
      }
      guard let m = left.first(where: { NodeIPC.same($0.service, name) }) else { return (false, []) }
      return (false, m.grants.filter { $0.viaSvc && !NodeIPC.same($0.service, "env") }.map { $0.service })
    }
    if waits { return true }
    for u in uses where isHeld(u) { return true }
    return false
  }

  /// What holds `name`, for the log: the locked part it waits for, or the service it uses that does; nil if nothing does.
  func whyHeld(_ name: String) -> String? {
    guard isHeld(name) else { return nil }
    // Read with no closure: a short String that comes through one may be corrupt on arm64 (CLAUDE.md, "Toolchain pitfalls").
    var on: [UInt8] = [], uses: [Manifest.Grant] = []
    mutex.lock()
    if let s = services.first(where: { NodeIPC.same($0.manifest.service, name) }) {
      if !s.lockedOn.isEmpty { on = Array(s.lockedOn[0].utf8) }
    } else if let m = left.first(where: { NodeIPC.same($0.service, name) }) {
      uses = m.grants
    }
    mutex.unlock()
    if !on.isEmpty { return String(decoding: on + Array(", which is locked".utf8), as: UTF8.self) }
    for g in uses where g.viaSvc && !NodeIPC.same(g.service, "env") {
      guard let why = whyHeld(g.service) else { continue }
      return String(decoding: Array(g.service.utf8) + Array(", which waits for ".utf8) + Array(why.utf8), as: UTF8.self)
    }
    return nil
  }

  /// Says once why `m` isn't started yet.
  func saysWhy(_ m: Manifest) {
    let first = locked { () -> Bool in
      if saidWhy.contains(where: { NodeIPC.same($0, m.service) }) { return false }
      saidWhy.append(m.service)
      return true
    }
    if first, let why = whyHeld(m.service) { log?("\(m.service) isn't started yet: it waits for \(why)") }
  }

  /// Whether `name` is still to answer, in this launch or as it starts again.
  func isComing(_ name: String) -> Bool {
    locked {
      if let s = services.first(where: { NodeIPC.same($0.manifest.service, name) }) { return s.starting && s.export?.answered != true }
      return left.contains { NodeIPC.same($0.service, name) }
    }
  }

  /// Points `tree`'s node `name` at `names` of `target`'s instance: at once,
  /// or, while that is locked, at a channel whose calls wait until it opens.
  /// `holder` is the service it is mounted in, as it starts.
  func point(_ tree: NodeTree, _ name: String, at names: [String], of target: Service, _ export: Export,
             for holder: Service? = nil) throws(NodeIPC.NodeClient.Failure) {
    guard isLocked(export, names) else {
      tree.mount(name, try export.open(names), removeWhenGone: false)
      return
    }
    let end: RawHandle
    do throws(Status) { end = try unserved(tree, name) } catch { throw .transport(error) }
    let part = target.manifest.service + "'s " + (names.first ?? "tree")
    locked { holder?.lockedOn.append(part) }
    follow(Later(service: target.manifest.service, tree: tree, name: name, subpath: names, end: end), target, export) { [self] in
      locked { if let i = holder?.lockedOn.firstIndex(where: { NodeIPC.same($0, part) }) { holder?.lockedOn.remove(at: i) } }
    }
  }

  /// A channel at `tree`'s node `name` whose calls wait: its serving end.
  func unserved(_ tree: NodeTree, _ name: String) throws(Status) -> RawHandle {
    let ends = try dispatcher.pair()
    tree.mount(name, ends.a, removeWhenGone: false)
    return ends.b.release()
  }

  /// Opens what `l` waits for in `target`'s instance, however long it takes, on a thread of its own, then serves it to who waits.
  func follow(_ l: Later, _ target: Service, _ export: Export, _ done: @escaping @Sendable () -> Void = {}) {
    guard let root = try? export.open([]) else {
      refuse(l.end)
      return done()
    }
    let raw = root.release()
    let waiter = try? Worker { [self] in
      defer { done() }
      // Its own client, with no bound.
      var client = NodeIPC.NodeClient(channel: Handle(raw: raw))
      let path = l.subpath.joined(separator: "/")
      guard let first = try? client.open(path).takeChannel(), let next = try? client.open(path).takeChannel() else {
        // The service ended first, or has no such path: what waits hears that.
        refuse(l.end)
        return
      }
      // What waits goes on through a tree that leads there; what comes from now on goes straight.
      let relay = NodeTree(dispatcher: dispatcher)
      let node = relay.mount("at", first, removeWhenGone: false)
      try? relay.serve(Handle(raw: l.end), at: node)
      if locked({ target.export === export }) { l.tree.mount(l.name, next, removeWhenGone: false) }
    }
    if waiter == nil {
      close(raw: raw)
      refuse(l.end)
      done()
    }
  }

  /// `g`, a mount of a service that is held, in `startup`: its calls wait until that service has answered.
  func mountLater(_ g: Manifest.Grant, _ name: String, _ forwarders: NodeTree, into startup: Startup) throws(Status) {
    if forwarders.node(name) == nil {
      let end = try unserved(forwarders, name)
      locked { laterMounts.append(Later(service: g.service, tree: forwarders, name: name, subpath: g.subpath, end: end)) }
    }
    guard let node = forwarders.node(name) else { throw .noResources }
    startup.mount(try served(forwarders, at: node), at: g.path, g.placement, create: g.create)
  }

  /// `s` has answered on `export`: the mounts given out before it did lead to it.
  func pointLater(_ s: Service, _ export: Export) {
    for l in takeLater(s.manifest.service) {
      locked { s.mountedBy.append((l.tree, l.name, l.subpath)) }
      follow(l, s, export)
    }
  }

  /// `name` didn't answer: who waits for it hears that, and its next start is theirs.
  func refuseLater(_ name: String) {
    for l in takeLater(name) {
      refuse(l.end)
      locked { services.first { NodeIPC.same($0.manifest.service, name) }?.mountedBy.append((l.tree, l.name, l.subpath)) }
    }
  }

  func takeLater(_ name: String) -> [Later] {
    locked {
      let mine = laterMounts.filter { NodeIPC.same($0.service, name) }
      laterMounts.removeAll { NodeIPC.same($0.service, name) }
      return mine
    }
  }

  /// Closes a pair's serving end, and tells who waits on it.
  func refuse(_ end: RawHandle) {
#if hasFeature(Embedded) || VECTRAOS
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
