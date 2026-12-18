// [BM] A served tree: directories and files answered over Node (the protocol in Node.swift). A request comes on a session bound to a node
// (IPCService's `ipcCurrent`), and begins its batches there; `openFid` keeps a node open as a fid of the session until `clunk` or the session's
// end. A leaf is made by a closure each read (`file`), or by a pair of closures (`text`: a ctl leaf), or is Memory (`memory`), or a service
// (`service`: opening it gives an endpoint, or a node capability of this server's own, for another protocol). Writers, `create` and `remove`
// change the tree, and `watch` sends `changed` events down the watcher's session (the event ring) for each change after it.

import IPC

/// A handle in a class, for tables (a `~Copyable` can't be an array element).
public final class HeldHandle {
  public let handle: Handle
  public init(_ handle: consuming Handle) { self.handle = handle }
}

public final class TreeNode {
  public let id: UInt64
  public var name: String
  public let kind: NodeIPC.NodeKind
  public var children: [TreeNode] = []
  public var content: (() -> [UInt8])?
  /// Takes a write at an offset; its error, or nil. Nil closure: read-only.
  public var writer: ((UInt64, [UInt8]) -> NodeIPC.NodeError?)?
  public var parent: UInt64
  public var version: UInt32 = 0
  /// A directory that lets a client make files in it (empty ones of bytes, written and read back).
  public var creatable = false
  /// A node a client may remove.
  public var removable = false
  /// Bytes a created file keeps.
  var stored: [UInt8] = []
  var isStored = false
  /// A Memory node's contents and size.
  var memory: HeldHandle?
  var memorySize: UInt64 = 0
  /// A service node's endpoint (nil: this server's own).
  var endpoint: HeldHandle?
  var gone = false

  init(id: UInt64, name: String, kind: NodeIPC.NodeKind, parent: UInt64, content: (() -> [UInt8])?) {
    self.id = id; self.name = name; self.kind = kind; self.parent = parent; self.content = content
  }
}

public final class Tree {
  public var nodes: [TreeNode] = []
  // open fids: (session, fid, node)
  var fidSessions: [UInt64] = []
  var fidNumbers: [UInt32] = []
  var fidNodes: [UInt64] = []
  // watchers: (session, node)
  var watchSessions: [UInt64] = []
  var watchNodes: [UInt64] = []
  // the last changes, for a watch that asks for those since a number
  var log: [NodeIPC.Change] = []
  public private(set) var sequence: UInt64 = 0
  static let logLimit = 256
  /// Called with (node) after a client wrote to or removed a node, or made one (for a server that keeps its own state).
  public var onChange: ((NodeIPC.ChangeKind, TreeNode) -> Void)?
  /// The node a closed client capability last named, for `lastClosed` (a server that waits for its client to let go).
  public private(set) var lastClosed: UInt64 = 0

  public init() { nodes.append(TreeNode(id: 0, name: "", kind: .directory, parent: 0, content: nil)) }

  public var root: TreeNode { nodes[0] }

  func add(_ n: TreeNode, to parent: TreeNode) {
    nodes.append(n); parent.children.append(n)
    parent.version &+= 1
    changed(.created, node: parent.id, name: n.name)
  }

  @discardableResult
  public func directory(_ name: String, in parent: TreeNode) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .directory, parent: parent.id, content: nil)
    add(n, to: parent)
    return n
  }

  @discardableResult
  public func file(_ name: String, in parent: TreeNode, _ content: @escaping () -> [UInt8]) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: content)
    add(n, to: parent)
    return n
  }

  /// A leaf read as `read` says and written as `write` says (the bytes of one write: a ctl command; an error is the write's).
  @discardableResult
  public func text(_ name: String, in parent: TreeNode, read: @escaping () -> [UInt8], write: ((UInt64, [UInt8]) -> NodeIPC.NodeError?)? = nil) -> TreeNode {
    let n = file(name, in: parent, read)
    n.writer = write
    return n
  }

  /// A file of bytes that clients may rewrite.
  @discardableResult
  public func bytes(_ name: String, in parent: TreeNode, _ initial: [UInt8] = []) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: nil)
    n.stored = initial; n.isStored = true
    n.content = { n.stored }
    add(n, to: parent)
    return n
  }

  /// A Memory leaf: `memory(executable:)` on it gives a read-only copy of `handle`; `size` bytes are the file's.
  @discardableResult
  public func memory(_ name: String, in parent: TreeNode, handle: consuming Handle, size: UInt64) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: nil)
    n.memory = HeldHandle(handle); n.memorySize = size
    add(n, to: parent)
    return n
  }

  /// A service leaf: opening it gives `endpoint` (a copy that calls), or with none, a capability for this server's own endpoint bound to the node.
  @discardableResult
  public func service(_ name: String, in parent: TreeNode, endpoint: consuming Handle? = nil) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .service, parent: parent.id, content: nil)
    if let e = endpoint.take() { n.endpoint = HeldHandle(e) }
    add(n, to: parent)
    return n
  }

  /// The node's contents changed (a reader sees new bytes): its version moves and its watchers hear.
  public func touch(_ n: TreeNode) {
    n.version &+= 1
    changed(.modified, node: n.id, name: "")
  }

  /// The node is gone: removed from its directory and unreachable. Its children go with it.
  public func remove(_ n: TreeNode) {
    guard n.id != 0, !n.gone else { return }
    for c in n.children { remove(c) }
    n.gone = true
    let p = nodes[Int(n.parent)]
    var i = 0
    while i < p.children.count { if p.children[i] === n { p.children.remove(at: i); break }; i += 1 }
    p.version &+= 1
    n.memory = nil; n.endpoint = nil
    changed(.removed, node: p.id, name: n.name)
  }

  func changed(_ kind: NodeIPC.ChangeKind, node: UInt64, name: String) {
    sequence &+= 1
    let c = NodeIPC.Change(seq: sequence, node: node, kind: kind, name: name)
    log.append(c)
    if log.count > Tree.logLimit { log.removeFirst(log.count - Tree.logLimit) }
    var i = 0
    while i < watchSessions.count {
      if watchNodes[i] == node { send(c, to: watchSessions[i]) }
      i += 1
    }
  }

  func send(_ c: NodeIPC.Change, to session: UInt64) {
    guard let connection = IPCService.current?.connection(for: session) else { return }
    do throws(IPCError<Never>) { try NodeIPC.NodeEventSender.sendChanged(c, on: connection) } catch {}
  }

  /// The session ended: its fids and watches go.
  public func sessionEnded(_ session: UInt64) {
    var i = 0
    while i < fidSessions.count {
      if fidSessions[i] == session { fidSessions.remove(at: i); fidNumbers.remove(at: i); fidNodes.remove(at: i) } else { i += 1 }
    }
    i = 0
    while i < watchSessions.count {
      if watchSessions[i] == session { watchSessions.remove(at: i); watchNodes.remove(at: i) } else { i += 1 }
    }
  }

  /// A capability for `node` was closed (`ipcOnGone` with session 0).
  public func capabilityClosed(_ node: UInt64) { lastClosed = node }

  func fid(_ session: UInt64, _ number: UInt32) -> Int? {
    var i = 0
    while i < fidSessions.count { if fidSessions[i] == session, fidNumbers[i] == number { return i }; i += 1 }
    return nil
  }

  func qid(_ n: TreeNode) -> NodeIPC.Qid { NodeIPC.Qid(path: n.id, version: n.version, kind: n.kind) }

  func size(_ n: TreeNode) -> UInt64 {
    if n.memory != nil { return n.memorySize }
    guard n.kind == .file else { return 0 }
    return UInt64(n.content?().count ?? 0)
  }

  func stat(_ n: TreeNode, _ fields: UInt32) -> NodeIPC.Stat {
    NodeIPC.Stat(qid: qid(n), name: n.name, size: fields & NodeIPC.Fields.size != 0 ? size(n) : 0, modified: 0, attributes: [])
  }

  /// Runs `ops` from node `start`: the results, and the first failure.
  func run(_ ops: [NodeIPC.Op], from start: UInt64) -> (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64) {
    var results: [NodeIPC.Outcome] = []
    var current = start
    var index: UInt32 = 0
    func fail(_ e: NodeIPC.NodeError) -> NodeIPC.Failure { NodeIPC.Failure(index: index, code: e.rawValue) }
    if ops.count > NodeIPC.maxOps { return ([], NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.tooManyOps.rawValue), current) }
    for op in ops {
      let here = nodes[Int(current)]
      if here.gone { return (results, fail(.notFound), current) }
      switch op {
      case .walk(let names):
        if names.count > NodeIPC.maxWalk { return (results, fail(.tooManyNames), current) }
        var walked: [NodeIPC.Qid] = []
        var node = here
        for name in names {
          if !NodeIPC.isValidName(name) { return (results, fail(.badName), current) }
          if node.kind != .directory { return (results, fail(.notDirectory), current) }
          var found: TreeNode? = nil
          for c in node.children where NodeIPC.same(c.name, name) { found = c; break }
          guard let next = found else { return (results, fail(.notFound), current) }
          node = next; walked.append(qid(node))
        }
        current = node.id
        results.append(.walked(walked))
      case .stat(let fields):
        results.append(.stat(stat(here, fields)))
      case .readdir(let cursor, let max, let fields):
        guard here.kind == .directory else { return (results, fail(.notDirectory), current) }
        var entries: [NodeIPC.Stat] = []
        var at = Int(cursor)
        while at < here.children.count, entries.count < Int(max) { entries.append(stat(here.children[at], fields)); at += 1 }
        results.append(.dir(NodeIPC.DirBatch(entries: entries, next: UInt64(at), done: at >= here.children.count)))
      case .read(let offset, let max):
        guard here.kind != .directory else { return (results, fail(.isDirectory), current) }
        guard let content = here.content else { return (results, fail(.unsupported), current) }
        let bytes = content()
        let start = Swift.min(Int(offset), bytes.count)
        let end = Swift.min(start + Swift.min(Int(max), NodeIPC.maxIO), bytes.count)
        results.append(.data(Array(bytes[start..<end])))
      case .write(let offset, let data):
        guard here.kind != .directory else { return (results, fail(.isDirectory), current) }
        if here.isStored {
          guard data.count <= NodeIPC.maxIO, offset <= UInt64(here.stored.count) else { return (results, fail(.invalid), current) }
          let at = Int(offset)
          if at + data.count > here.stored.count { here.stored += [UInt8](repeating: 0, count: at + data.count - here.stored.count) }
          var i = 0
          while i < data.count { here.stored[at + i] = data[i]; i += 1 }
          touch(here)
          onChange?(.modified, here)
        } else {
          guard let writer = here.writer else { return (results, fail(.unsupported), current) }
          if let e = writer(offset, data) { return (results, fail(e), current) }
          touch(here)
        }
        results.append(.wrote(UInt32(data.count)))
      case .watch(let since):
        if let session = watchSession {
          var present = false
          var i = 0
          while i < watchSessions.count { if watchSessions[i] == session, watchNodes[i] == current { present = true }; i += 1 }
          if !present { watchSessions.append(session); watchNodes.append(current) }
          for c in log where c.seq > since && c.node == current { send(c, to: session) }
        }
        results.append(.watching(sequence))
      case .create(let name, let kind):
        guard here.kind == .directory else { return (results, fail(.notDirectory), current) }
        guard here.creatable else { return (results, fail(.unsupported), current) }
        if !NodeIPC.isValidName(name) { return (results, fail(.badName), current) }
        for c in here.children where NodeIPC.same(c.name, name) { return (results, fail(.exists), current) }
        let made: TreeNode
        switch kind {
        case .file: made = bytes(name, in: here)
        case .directory: made = directory(name, in: here); made.creatable = true
        case .service: return (results, fail(.unsupported), current)
        }
        made.removable = true
        onChange?(.created, made)
        current = made.id
        results.append(.created(qid(made)))
      case .remove:
        guard here.id != 0, here.removable else { return (results, fail(.denied), current) }
        if !here.children.isEmpty { return (results, fail(.notEmpty), current) }
        onChange?(.removed, here)
        remove(here)
        results.append(.removed)
      }
      index += 1
    }
    return (results, nil, current)
  }

  /// The session whose batch is running (for `watch`).
  var watchSession: UInt64? { ipcCurrent.session == 0 ? nil : ipcCurrent.session }
}

/// The Node protocol over a Tree, for IPCService's context (the session and node a request came on).
public struct TreeServer: NodeIPC.NodeHandler {
  let tree: Tree
  public init(tree: Tree) { self.tree = tree }

  public mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    let r = tree.run(ops, from: ipcCurrent.node)
    return reply(r, open: open, ops: ops.count)
  }

  /// The reply to a batch: with `open`, a capability for the node it ended at (for a service node of another endpoint, a copy of that).
  func reply(_ r: (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64), open: Bool, ops: Int) -> NodeIPC.Reply {
    if open && r.failure == nil {
      let n = tree.nodes[Int(r.current)]
      if n.kind == .service, let e = n.endpoint {
        guard let cap = try? e.handle.copy(Rights.call | Rights.grant) else {
          return NodeIPC.Reply(results: r.results, failure: NodeIPC.Failure(index: UInt32(ops), code: NodeIPC.NodeError.io.rawValue), node: nil)
        }
        return NodeIPC.Reply(results: r.results, failure: nil, node: cap)
      }
      guard let cap = try? IPCService.current?.mint(node: r.current) else {
        return NodeIPC.Reply(results: r.results, failure: NodeIPC.Failure(index: UInt32(ops), code: NodeIPC.NodeError.io.rawValue), node: nil)
      }
      return NodeIPC.Reply(results: r.results, failure: nil, node: cap)
    }
    return NodeIPC.Reply(results: r.results, failure: r.failure, node: nil)
  }

  public mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) { throw .unsupported }

  public mutating func memory(executable: Bool) throws(NodeIPC.NodeError) -> NodeIPC.Memory {
    let n = tree.nodes[Int(ipcCurrent.node)]
    guard let held = n.memory, !n.gone else { throw .unsupported }
    if executable { throw .denied }
    guard let copy = try? held.handle.copy(Rights.mapRead | Rights.inspect | Rights.grant) else { throw .io }
    return NodeIPC.Memory(vmo: copy, size: n.memorySize)
  }

  public mutating func wstat(_ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) {
    let n = tree.nodes[Int(ipcCurrent.node)]
    guard n.id != 0, !n.gone, n.removable else { throw .denied }
    if let size = change.size {
      guard n.isStored, size <= UInt64(NodeIPC.maxIO) * 32 else { throw .unsupported }
      let want = Int(size)
      if want < n.stored.count { n.stored.removeLast(n.stored.count - want) } else { n.stored += [UInt8](repeating: 0, count: want - n.stored.count) }
    }
    if let name = change.name {
      guard NodeIPC.isValidName(name) else { throw .badName }
      for c in tree.nodes[Int(n.parent)].children where c !== n && NodeIPC.same(c.name, name) { throw .exists }
      n.name = name
    }
    tree.touch(n)
  }

  public mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    let r = tree.run(ops, from: ipcCurrent.node)
    let n = tree.nodes[Int(r.current)]
    let node = reply(r, open: true, ops: ops.count)
    var data: [UInt8]? = nil
    if r.failure == nil, max > 0, n.kind == .file, n.writer == nil || n.isStored, let content = n.content {
      data = Array(content().prefix(Swift.min(Int(max), NodeIPC.maxIO)))
    }
    return NodeIPC.Ahead(node, data: data)
  }

  public mutating func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Ahead {
    try self.clunk(clunk)
    if tree.fid(ipcCurrent.session, fid) != nil { throw .exists }
    let r = tree.run(ops, from: ipcCurrent.node)
    if r.failure != nil { return NodeIPC.Ahead(results: r.results, failure: r.failure, node: nil, data: nil) }
    tree.fidSessions.append(ipcCurrent.session); tree.fidNumbers.append(fid); tree.fidNodes.append(r.current)
    var data: [UInt8]? = nil
    let n = tree.nodes[Int(r.current)]
    if ahead > 0, n.kind == .file, n.writer == nil || n.isStored, let content = n.content { data = Array(content().prefix(Swift.min(Int(ahead), NodeIPC.maxIO))) }
    return NodeIPC.Ahead(results: r.results, failure: nil, node: nil, data: data)
  }

  public mutating func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Reply {
    try self.clunk(clunk)
    guard let i = tree.fid(ipcCurrent.session, fid) else { throw .notFound }
    for op in ops { if case .watch = op { throw .unsupported } }
    let r = tree.run(ops, from: tree.fidNodes[i])
    return reply(r, open: open, ops: ops.count)
  }

  public mutating func clunk(_ fids: [UInt32]) throws(NodeIPC.NodeError) {
    for f in fids { if let i = tree.fid(ipcCurrent.session, f) { tree.fidSessions.remove(at: i); tree.fidNumbers.remove(at: i); tree.fidNodes.remove(at: i) } }
  }

  public mutating func clone(_ node: consuming Handle) { close(raw: node.release()) }
}

extension NodeIPC.Reply {
  /// The channel the batch opened, if any (the reply is spent).
  public consuming func takeNode() -> Handle? {
    let node = self.node
    return node
  }
}
