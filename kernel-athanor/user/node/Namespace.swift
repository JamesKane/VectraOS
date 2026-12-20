// [BM] A program's namespace: a table of mounts, each a path and a service handle that serves Node at its root. A path is resolved by its
// longest mount; the rest is walked in one batch on a session kept for the mount. `open`, `connect` and `memory` ask the server for a capability
// for the node and attach a session of their own (or use the capability as it is: for a service node, the endpoint it names).

import IPC

public enum NamespaceError: Error, Equatable, Sendable {
  case notFound, notMounted, badPath, denied, exists, notDirectory, isDirectory, unsupported, invalid, io, transport(Status), protocolError

  /// What went wrong, for a log line.
  public var text: String {
    switch self {
    case .notFound: "not found"
    case .notMounted: "not mounted"
    case .badPath: "bad path"
    case .denied: "denied"
    case .exists: "exists"
    case .notDirectory: "not a directory"
    case .isDirectory: "is a directory"
    case .unsupported: "unsupported"
    case .invalid: "invalid"
    case .io: "i/o error"
    case .transport(let s): s == .timedOut ? "timed out" : "transport status " + String(s.rawValue)
    case .protocolError: "protocol error"
    }
  }

  public init(_ e: NodeIPC.NodeClient.Failure) {
    switch e {
    case .remote(let r):
      switch r {
      case .notFound: self = .notFound
      case .notDirectory: self = .notDirectory
      case .isDirectory: self = .isDirectory
      case .exists: self = .exists
      case .denied: self = .denied
      case .unsupported: self = .unsupported
      case .invalid, .badName, .tooManyNames, .tooManyOps: self = .invalid
      default: self = .io
      }
    case .transport(let s): self = .transport(s)
    default: self = .protocolError
    }
  }
}

/// One mount: a service handle, and the session kept on it.
final class Mount {
  let path: [String]
  let service: HeldHandle
  var client: NodeIPC.NodeClient?
  init(path: [String], service: consuming Handle) { self.path = path; self.service = HeldHandle(service) }
}

public final class Namespace {
  var mounts: [Mount] = []
  /// A mount keeps one session and a call takes it for its length, so calls on a mount (from any thread of the program) run one at a time.
  let gate = Lock()

  public init() {}

  /// The names of an absolute path ("/a/b"), "." and ".." resolved by name.
  public static func clean(_ path: String) throws(NamespaceError) -> [String] {
    let names = NodeIPC.resolved(NodeIPC.names(path))
    for n in names where NodeIPC.same(n, "..") { throw .badPath }
    return names
  }

  /// Mounts the service `channel` (one that serves Node) at `path`, over any mount already there.
  public func mount(_ channel: consuming Handle, at path: String) throws(NamespaceError) {
    let names = try Namespace.clean(path)
    var i = 0
    while i < mounts.count {
      if mounts[i].path.count == names.count, same(mounts[i].path, names) { mounts.remove(at: i); continue }
      i += 1
    }
    mounts.append(Mount(path: names, service: channel))
  }

  public func unmount(_ path: String) throws(NamespaceError) {
    let names = try Namespace.clean(path)
    var i = 0
    while i < mounts.count { if same(mounts[i].path, names) { mounts.remove(at: i); return }; i += 1 }
    throw .notMounted
  }

  public var mountPaths: [[String]] { mounts.map { $0.path } }

  func same(_ a: [String], _ b: [String]) -> Bool {
    guard a.count == b.count else { return false }
    var i = 0
    while i < a.count { if !NodeIPC.same(a[i], b[i]) { return false }; i += 1 }
    return true
  }

  /// The mount `path` is under (the longest), and the names after it.
  func locate(_ path: String) throws(NamespaceError) -> (mount: Mount, rest: [String]) {
    let names = try Namespace.clean(path)
    var best: Mount? = nil
    for m in mounts where m.path.count <= names.count && same(m.path, Array(names[0..<m.path.count])) {
      if best == nil || m.path.count > best!.path.count { best = m }
    }
    guard let mount = best else { throw .notFound }
    return (mount, Array(names[mount.path.count...]))
  }

  /// The mount's session, made on first use.
  func session(_ mount: Mount) throws(NamespaceError) {
    if mount.client != nil { return }
    do throws(Status) {
      let s = try IPCSession.attach(to: mount.service.handle)
      mount.client = NodeIPC.NodeClient(session: s)
    } catch { throw .transport(error) }
  }

  /// Runs `body` on the mount's session. A service that was restarted refuses the old session (stale): the session is dropped and made again,
  /// once, and `body` runs on the new one.
  func with<R: ~Copyable>(_ mount: Mount, _ body: (inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) -> R) throws(NamespaceError) -> R {
    var again = true
    gate.lock(); defer { gate.unlock() }
    while true {
      try session(mount)
      var client = mount.client.take()!
      var result: R? = nil
      var failure: NodeIPC.NodeClient.Failure? = nil
      do throws(NodeIPC.NodeClient.Failure) { result = try body(&client) } catch { failure = error }
      mount.client = consume client
      if let failure {
        if again, case .transport(.stale) = failure { mount.client = nil; again = false; continue }
        throw NamespaceError(failure)
      }
      return result.take()!
    }
  }

  /// A client of the node at `path`, on a session of its own.
  public func open(_ path: String) throws(NamespaceError) -> NodeIPC.NodeClient {
    let (mount, rest) = try locate(path)
    let cap: Handle = try with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.capability(joined(rest)) }
    do throws(NodeIPC.NodeClient.Failure) { return try NodeIPC.NodeClient(capability: cap) } catch { throw NamespaceError(error) }
  }

  /// The channel to the service node at `path`: its endpoint, to attach a session of its protocol to.
  public func connect(_ path: String) throws(NamespaceError) -> Handle {
    let (mount, rest) = try locate(path)
    return try with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.capability(joined(rest)) }
  }

  public func stat(_ path: String, fields: UInt32 = NodeIPC.Fields.all) throws(NamespaceError) -> NodeIPC.Stat {
    let (mount, rest) = try locate(path)
    return try with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.stat(joined(rest), fields: fields) }
  }

  public func readText(_ path: String) -> String? {
    guard let (mount, rest) = try? locate(path) else { return nil }
    return try? with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.readText(joined(rest)) }
  }

  public func writeText(_ path: String, _ text: String) -> Bool {
    guard let (mount, rest) = try? locate(path) else { return false }
    return (try? with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.writeText(text, joined(rest)) }) != nil
  }

  public func list(_ path: String, fields: UInt32 = NodeIPC.Fields.all) throws(NamespaceError) -> [NodeIPC.Stat] {
    let (mount, rest) = try locate(path)
    return try with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.list(joined(rest), fields: fields) }
  }

  public func create(_ path: String, kind: NodeIPC.NodeKind) throws(NamespaceError) {
    let names = try Namespace.clean(path)
    guard let name = names.last else { throw .badPath }
    let (mount, rest) = try locate(path)
    let parent = Array(rest.dropLast())
    try with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.create(name, kind: kind, in: joined(parent)) }
  }

  /// Changes the node at `path` (Node's `wstat`): renames it in its directory, sets its time, or cuts or grows a file.
  public func wstat(_ path: String, _ change: NodeIPC.Wstat) throws(NamespaceError) {
    var client = try open(path)
    do throws(NodeIPC.NodeClient.Failure) { try client.wstat(change) } catch { throw NamespaceError(error) }
  }

  public func remove(_ path: String) throws(NamespaceError) {
    let (mount, rest) = try locate(path)
    try with(mount) { (c: inout NodeIPC.NodeClient) throws(NodeIPC.NodeClient.Failure) in try c.remove(joined(rest)) }
  }

  /// The node's contents as Memory (a file's), a read-only copy.
  public func memory(_ path: String, executable: Bool) throws(NamespaceError) -> NodeIPC.Memory {
    var client = try open(path)
    do throws(IPCError<NodeIPC.NodeError>) { return try client.memory(executable: executable) } catch { throw NamespaceError(error) }
  }
}

/// Names as a path ("a/b").
func joined(_ names: [String]) -> String {
  var out = ""
  var first = true
  for n in names { if !first { out += "/" }; out += n; first = false }
  return out
}

extension Namespace {
  /// The namespace a program started with: each `nsDir` handle of its startup block (argument i) is a service that serves Node, mounted at its names[i]. The only place a program's roots are built.
  public convenience init(_ started: inout Started) {
    self.init()
    var i: UInt32 = 0
    while let h = started.take(HandleType.nsDir, argument: i) {
      if Int(i) < started.names.count { try? mount(h, at: started.names[Int(i)]) }
      i += 1
    }
  }
}
