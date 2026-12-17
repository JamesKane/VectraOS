// [BM] A served tree: directories and files whose bytes are made when read, answered over Node (the protocol in Node.swift). A request
// comes on a session bound to a node (IPCService's `ipcCurrent`), and begins its batches there; `openFid` keeps a node open as a fid of
// the session until `clunk` or the session's end. Writes, creation, watches, memory and rings answer `unsupported`: the tree is read-only.

import IPC

public final class TreeNode {
  public let id: UInt64
  public let name: String
  public let kind: NodeIPC.NodeKind
  public var children: [TreeNode] = []
  public var content: (() -> [UInt8])?
  public var parent: UInt64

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

  public init() { nodes.append(TreeNode(id: 0, name: "", kind: .directory, parent: 0, content: nil)) }

  public var root: TreeNode { nodes[0] }

  @discardableResult
  public func directory(_ name: String, in parent: TreeNode) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .directory, parent: parent.id, content: nil)
    nodes.append(n); parent.children.append(n)
    return n
  }

  @discardableResult
  public func file(_ name: String, in parent: TreeNode, _ content: @escaping () -> [UInt8]) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: content)
    nodes.append(n); parent.children.append(n)
    return n
  }

  /// The session ended: its fids go.
  public func sessionEnded(_ session: UInt64) {
    var i = 0
    while i < fidSessions.count {
      if fidSessions[i] == session { fidSessions.remove(at: i); fidNumbers.remove(at: i); fidNodes.remove(at: i) } else { i += 1 }
    }
  }

  func fid(_ session: UInt64, _ number: UInt32) -> Int? {
    var i = 0
    while i < fidSessions.count { if fidSessions[i] == session, fidNumbers[i] == number { return i }; i += 1 }
    return nil
  }

  func qid(_ n: TreeNode) -> NodeIPC.Qid { NodeIPC.Qid(path: n.id, version: 0, kind: n.kind) }

  func stat(_ n: TreeNode, _ fields: UInt32) -> NodeIPC.Stat {
    let size: UInt64 = fields & NodeIPC.Fields.size != 0 && n.kind == .file ? UInt64(n.content?().count ?? 0) : 0
    return NodeIPC.Stat(qid: qid(n), name: n.name, size: size, modified: 0, attributes: [])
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
      case .write, .watch, .create, .remove:
        return (results, fail(.unsupported), current)
      }
      index += 1
    }
    return (results, nil, current)
  }
}

/// The Node protocol over a Tree, for IPCService's context (the session and node a request came on).
public struct TreeServer: NodeIPC.NodeHandler {
  let tree: Tree
  public init(tree: Tree) { self.tree = tree }

  public mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    let r = tree.run(ops, from: ipcCurrent.node)
    return reply(r, open: open, ops: ops.count)
  }

  /// The reply to a batch: with `open`, a capability for the node it ended at.
  func reply(_ r: (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64), open: Bool, ops: Int) -> NodeIPC.Reply {
    if open && r.failure == nil {
      guard let cap = try? IPCService.current?.mint(node: r.current) else {
        return NodeIPC.Reply(results: r.results, failure: NodeIPC.Failure(index: UInt32(ops), code: NodeIPC.NodeError.io.rawValue), node: nil)
      }
      return NodeIPC.Reply(results: r.results, failure: nil, node: cap)
    }
    return NodeIPC.Reply(results: r.results, failure: r.failure, node: nil)
  }

  public mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) { throw .unsupported }
  public mutating func memory(executable: Bool) throws(NodeIPC.NodeError) -> NodeIPC.Memory { throw .unsupported }
  public mutating func wstat(_ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) { throw .unsupported }

  public mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: UInt32(ops.count), code: NodeIPC.NodeError.unsupported.rawValue), node: nil, data: nil)
  }

  public mutating func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Ahead {
    try self.clunk(clunk)
    if tree.fid(ipcCurrent.session, fid) != nil { throw .exists }
    let r = tree.run(ops, from: ipcCurrent.node)
    if r.failure != nil { return NodeIPC.Ahead(results: r.results, failure: r.failure, node: nil, data: nil) }
    tree.fidSessions.append(ipcCurrent.session); tree.fidNumbers.append(fid); tree.fidNodes.append(r.current)
    var data: [UInt8]? = nil
    let n = tree.nodes[Int(r.current)]
    if ahead > 0, n.kind == .file, let content = n.content { data = Array(content().prefix(Swift.min(Int(ahead), NodeIPC.maxIO))) }
    return NodeIPC.Ahead(results: r.results, failure: nil, node: nil, data: data)
  }

  public mutating func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Reply {
    try self.clunk(clunk)
    guard let i = tree.fid(ipcCurrent.session, fid) else { throw .notFound }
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
