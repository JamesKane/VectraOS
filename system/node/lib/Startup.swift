// SPDX-License-Identifier: BSD-3-Clause

// What a process's Startup (D65) says of Node: its namespace, as PA_NS_DIR
// handles each naming its path in the names table; its export, the server
// end of its own tree; and the session board. A launcher adds them, the
// process reads them back first thing:
//
//     let start = Startup.current
//     let ns = try Namespace(start)
//     if let export = start.export() { try tree.serve(export) }

import IPC

extension Startup {
  /// A namespace entry's info word: `index` into the names table, the
  /// union placement, whether it is marked for creating, and whether the
  /// namespace is sealed (any entry says so for all).
  static func nsInfo(_ index: Int, _ placement: Namespace.Placement, _ create: Bool, _ sealed: Bool) -> UInt32 {
    let p: UInt32 = switch placement {
    case .replace: 0
    case .before: 1
    case .after: 2
    }
    // The index has 12 bits (a message holds 64 handles, so a namespace never needs more).
    precondition(index < 1 << 12, "a startup names at most 4096 mounts")
    return HandleType.info(HandleType.nsDir, UInt32(index) | p << 12 | (create ? 1 << 14 : 0) | (sealed ? 1 << 15 : 0))
  }

  /// Adds `channel` (a Node channel) to the namespace at `path`; `sealed`:
  /// the namespace is (Namespace.seal: Plan 9's RFNOMNT, inherited).
  /// `reconnect`, the launcher's forwarder for a service's mount, goes
  /// with it as PA_NS_RECONNECT.
  public func mount(_ channel: consuming Handle, at path: String, _ placement: Namespace.Placement = .replace,
                    create: Bool = false, sealed: Bool = false, reconnect: consuming Handle? = nil) {
    names.append(path)
    let info = Self.nsInfo(names.count - 1, placement, create, sealed)
    add(channel, info: info)
    if let reconnect { add(reconnect, info: HandleType.info(HandleType.nsReconnect, info >> 16)) }
  }

  /// Adds `namespace` whole, for a child: each mount point, and each
  /// member of a union in its order, a new channel to the same node (and
  /// a forwarder of its own, where one reconnects), sealed if `namespace`
  /// is. Each is asked of its server.
  public func mount(_ namespace: Namespace) throws(NamespaceError) {
    let sealed = namespace.sealed
    for m in namespace.locked({ namespace.mounts }) {
      for (i, member) in m.members.enumerated() {
        let channel: Handle
        var forwarder: Handle? = nil
        do throws(NodeIPC.NodeClient.Failure) {
          forwarder = try member.forwarder()
          channel = try member.clone()
        } catch {
          throw NamespaceError(error)
        }
        mount(channel, at: "/" + m.path.joined(separator: "/"), i == 0 ? .replace : .after,
              create: member.create, sealed: sealed, reconnect: forwarder)
      }
    }
  }

  /// The channel to serve this process's own Node tree on, once.
  public func export() -> Handle? {
    #if hasFeature(Embedded)
    // (The launcher gives it as the program's one handle of its own, user0.)
    if let h = take(HandleType.info(HandleType.user0)) { return h }
    #endif
    return take(HandleType.info(HandleType.export))
  }

  /// The session's board, to post to /srv, once.
  public func board() -> SrvIPC.BoardClient? {
    guard let channel = take(HandleType.info(HandleType.srvBoard)) else { return nil }
    return SrvIPC.BoardClient(channel: channel)
  }
}

extension Namespace {
  /// The namespace `startup` gives: each PA_NS_DIR handle mounted at its
  /// name, in the order given (a union's members in theirs), with the
  /// PA_NS_RECONNECT of the same argument if there is one, sealed if one
  /// says so.
  public convenience init(_ startup: Startup) throws(NamespaceError) {
    self.init()
    let names = startup.names
    let sealed = startup.infos.contains { $0 & 0xFF == HandleType.nsDir && ($0 >> 16) & (1 << 15) != 0 }
    for info in startup.infos where info & 0xFF == HandleType.nsDir {
      let argument = info >> 16, index = Int(argument & 0xFFF)
      guard index < names.count, let channel = startup.take(info) else { throw .badPath }
      let placement: Placement = switch (argument >> 12) & 3 {
      case 1: .before
      case 2: .after
      default: .replace
      }
      try mount(channel, at: names[index], placement, create: argument & (1 << 14) != 0,
                reconnect: startup.take(HandleType.info(HandleType.nsReconnect, argument)))
    }
    if sealed { seal() }
  }
}

/// The process's namespace, made from its Startup once: whoever needs it (FDIO's paths, the SDK, the GPU stack's
/// registry) gets this one, since a Startup's handles are taken only once.
final class ProcessNamespace: @unchecked Sendable {
  let lock = Lock()
  var looked = false
  var namespace: Namespace?
}
let processNamespaceCell = ProcessNamespace()

extension Namespace {
  /// The namespace the process was started with, read from `Startup.current` the first time anyone asks, or nil if
  /// it has none.
  public static var process: Namespace? {
    processNamespaceCell.lock.withLock {
      if !processNamespaceCell.looked {
        processNamespaceCell.looked = true
        processNamespaceCell.namespace = try? Namespace(Startup.current)
      }
      return processNamespaceCell.namespace
    }
  }
}

#if hasFeature(Embedded)
extension StartupBuilder {
  /// Gives `child` a call handle to what `node` is on, at `path` in its
  /// namespace.
  public mutating func mount(_ path: String, _ node: borrowing Handle, in child: Spawned) throws(Status) {
    mount(path, raw: try child.give(node.raw, rights: Rights.call.bits | Rights.grant.bits))
  }

  /// Gives `child` `namespace` whole, as `Startup.mount(_:)` does: each
  /// member of each mount a new capability to the same node.
  public mutating func mount(_ namespace: Namespace, in child: Spawned) throws(NamespaceError) {
    let given = Startup()
    try given.mount(namespace)
    let at = names.count
    for info in given.infos {
      guard let handle = given.take(info) else { continue }
      let raw: UInt64
      do throws(Status) { raw = try child.give(handle.raw, rights: Rights.call.bits | Rights.grant.bits) } catch {
        throw .transport(error)
      }
      // The names are after those already here: the index moves with them.
      add(info & 0xFFFF, argument: info >> 16 + UInt32(at), raw: raw)
    }
    names += given.names
  }
}
#endif
