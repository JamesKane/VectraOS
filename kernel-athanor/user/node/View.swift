// [BM] A path-addressed view of a served tree, as services build theirs: `text`, `file`, `stream`, `changing`, `refresh`, `service`, `memory` at
// a path below the view's base, the directories along it made. The tree's nodes and requests are Tree.swift's; a view is only a way to add and
// find them. A server with a tree for each client makes a view for each (`Tree.makeView`): each base is a node no walk reaches above.

import IPC

public typealias NodeError = NodeIPC.NodeError

/// One session's own stream (a plumber's port, a prompt's queue): what a `NodeStream(perChannel:)` makes for each session attached at it.
public final class NodeStreamChannel: @unchecked Sendable {
  let take: (Int) throws(NodeError) -> [UInt8]?
  let write: (([UInt8]) throws(NodeError) -> UInt32?)?
  let closed: () -> Void

  public init(take: @escaping (Int) throws(NodeError) -> [UInt8]?, write: (([UInt8]) throws(NodeError) -> UInt32?)? = nil,
              closed: @escaping () -> Void = {}) {
    self.take = take
    self.write = write
    self.closed = closed
  }
}

/// What a stream node does: a read takes what is there (nil: none yet, the read waits; empty: the end), a write says how many bytes it took (nil:
/// none yet, the write waits).
public final class NodeStream: @unchecked Sendable {
  let take: (Int) -> [UInt8]?
  let write: (([UInt8]) throws(NodeError) -> UInt32?)?
  let opened: () -> Void
  let closed: () -> Void
  let perChannel: (() -> NodeStreamChannel)?

  public init(take: @escaping (Int) -> [UInt8]?, write: (([UInt8]) throws(NodeError) -> UInt32?)? = nil,
              opened: @escaping () -> Void = {}, closed: @escaping () -> Void = {}) {
    self.take = take
    self.write = write
    self.opened = opened
    self.closed = closed
    perChannel = nil
  }

  /// A stream each session attached at it reads on its own: `open` makes the session's (it is told when the session goes).
  public init(perChannel open: @escaping () -> NodeStreamChannel, write: (([UInt8]) throws(NodeError) -> UInt32?)? = nil) {
    take = { _ in [] }
    self.write = write
    opened = {}
    closed = {}
    perChannel = open
  }
}

public final class TreeView {
  public let tree: Tree
  public let base: TreeNode
  /// Whether its calls take the tree's lock: not a view a refresher is given (the request runs under it already).
  let locking: Bool

  init(tree: Tree, base: TreeNode, locking: Bool) { self.tree = tree; self.base = base; self.locking = locking }

  /// This view for use inside a handler: the request being served holds the tree's lock already, so its calls do not take it again.
  public var inHandler: TreeView { TreeView(tree: tree, base: base, locking: false) }

  func locked<R>(_ body: () -> R) -> R {
    if locking { tree.enter() }
    defer { if locking { tree.leave() } }
    return body()
  }

  /// The node at `path` below the base, if there is one.
  public func node(_ path: String) -> TreeNode? { locked { find(path) } }

  func find(_ path: String) -> TreeNode? {
    var here = base
    for name in NodeIPC.names(path) {
      var next: TreeNode? = nil
      for c in here.children where NodeIPC.same(c.name, name) { next = c; break }
      guard let n = next else { return nil }
      here = n
    }
    return here
  }

  /// The directory a path's last name goes in (the others made), and that name.
  func parent(of path: String) -> (TreeNode, String) {
    let names = NodeIPC.names(path)
    var here = base
    var i = 0
    while i + 1 < names.count {
      var next: TreeNode? = nil
      for c in here.children where NodeIPC.same(c.name, names[i]) { next = c; break }
      here = next ?? tree.makeDirectory(names[i], in: here)
      i += 1
    }
    return (here, names.last ?? "")
  }

  /// A leaf of kind `kind` at `path`, taking the place of one already there.
  func place(_ path: String, _ kind: NodeIPC.NodeKind, _ setup: (TreeNode) -> Void) -> TreeNode {
    locked {
      let (dir, name) = parent(of: path)
      for c in dir.children where NodeIPC.same(c.name, name) { tree.removeLocked(c); break }
      let n = tree.makeNode(name, kind: kind, in: dir)
      setup(n)
      return n
    }
  }

  @discardableResult
  public func directory(_ path: String) -> TreeNode {
    locked {
      let (dir, name) = parent(of: path)
      for c in dir.children where NodeIPC.same(c.name, name) { return c }
      return tree.makeDirectory(name, in: dir)
    }
  }

  /// A leaf read as `read` says and, if `write` is given, written as it says (one write's text, a ctl command).
  @discardableResult
  public func text(_ path: String, read: @escaping () -> String, write: ((String) throws(NodeError) -> Void)? = nil) -> TreeNode {
    place(path, .file) { n in
      n.content = { Array(read().utf8) }
      if let write {
        n.writer = { _, data in
          do throws(NodeError) { try write(String(decoding: data, as: UTF8.self)); return nil } catch { return error }
        }
      }
    }
  }

  /// A file that is a device: `size` bytes, read and written at offsets by `read` (nil: it failed) and `write` (the error, or nil).
  @discardableResult
  public func device(_ path: String, size: @escaping () -> UInt64, read: @escaping (UInt64, Int) -> [UInt8]?,
                     write: ((UInt64, [UInt8]) -> NodeError?)? = nil) -> TreeNode {
    place(path, .file) { n in
      n.ranged = read
      n.deviceSize = size
      n.writer = write
    }
  }

  /// A leaf with these bytes.
  @discardableResult
  public func file(_ path: String, _ text: String) -> TreeNode {
    let bytes = Array(text.utf8)
    return place(path, .file) { $0.content = { bytes } }
  }

  @discardableResult
  public func stream(_ path: String, _ stream: NodeStream) -> TreeNode {
    place(path, .file) { n in
      if let open = stream.perChannel {
        let channels = ChannelMap(open: open, shared: stream.write)
        n.stream = StreamSource(take: { session, max throws(NodeError) in try channels.channel(session).take(max) },
                                write: { session, data throws(NodeError) in try channels.write(session, data) })
        n.onAttach = { session in _ = channels.channel(session) }
        n.onDetach = { session in channels.close(session) }
      } else {
        var wrapped: ((UInt64, [UInt8]) throws(NodeError) -> UInt32?)? = nil
        if let w = stream.write { wrapped = { (_: UInt64, data: [UInt8]) throws(NodeError) -> UInt32? in try w(data) } }
        n.stream = StreamSource(take: { _, max in stream.take(max) }, write: wrapped)
        n.onAttach = { _ in stream.opened() }
        n.onDetach = { _ in stream.closed() }
      }
    }
  }

  /// A status answered on change: each session that reads it gets `text` at once, then a read waits until `text` differs from what that session
  /// read last (the server says `ready(node)` when it may have).
  @discardableResult
  public func changing(_ path: String, _ text: @escaping () -> String) -> TreeNode {
    let seen = SessionTable<[UInt8]>()
    let n = place(path, .file) { n in
      n.stream = StreamSource(take: { session, max in
        let now = Array(text().utf8)
        if let last = seen[session], last == now { return nil }
        seen[session] = now
        return Array(now.prefix(max))
      })
      n.onDetach = { session in seen[session] = nil }
    }
    return n
  }

  /// A node whose sessions speak another protocol: the server routes a request by `tag`.
  @discardableResult
  public func service(_ path: String, tag: UInt64) -> TreeNode {
    place(path, .service) { $0.tag = tag }
  }

  /// A directory whose entries `body` puts right whenever a batch walks into or lists it (the view it is given is the directory's, and takes no lock).
  public func refresh(_ path: String, _ body: @escaping (TreeView) -> Void) {
    let d = directory(path)
    locked { d.refresher = body }
  }

  public func remove(_ node: TreeNode) { locked { tree.removeLocked(node) } }

  /// Memory as a leaf's contents (`size` bytes), replacing any at `path`.
  @discardableResult
  public func memory(_ path: String, _ handle: consuming Handle, size: UInt64) -> TreeNode {
    var h: Handle? = handle
    return place(path, .file) { n in n.memory = HeldHandle(h.take()!); n.memorySize = size }
  }

  /// The leaf's memory replaced.
  public func setMemory(_ node: TreeNode, _ handle: consuming Handle, size: UInt64) {
    var h: Handle? = handle
    locked { node.memory = HeldHandle(h.take()!); node.memorySize = size }
    tree.touch(node)
  }

  public func ready(_ node: TreeNode) { tree.ready(node) }
}

extension Tree {
  /// The view of the tree's root.
  public var main: TreeView { TreeView(tree: self, base: nodes[0], locking: true) }

  /// A directory no walk reaches from the root, for a client of its own: a view of it, and the node id to mint a capability for.
  public func makeView() -> TreeView {
    enter(); defer { leave() }
    let n = TreeNode(id: UInt64(nodes.count), name: "", kind: .directory, parent: 0, content: nil)
    nodes.append(n)
    return TreeView(tree: self, base: n, locking: true)
  }

  func makeNode(_ name: String, kind: NodeIPC.NodeKind, in parent: TreeNode) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: kind, parent: parent.id, content: nil)
    add(n, to: parent)
    return n
  }
}

/// The channels of a stream that gives each session its own.
final class ChannelMap: @unchecked Sendable {
  let table = SessionTable<NodeStreamChannel>()
  let open: () -> NodeStreamChannel
  let shared: (([UInt8]) throws(NodeError) -> UInt32?)?
  init(open: @escaping () -> NodeStreamChannel, shared: (([UInt8]) throws(NodeError) -> UInt32?)?) { self.open = open; self.shared = shared }

  func channel(_ session: UInt64) -> NodeStreamChannel {
    if let c = table[session] { return c }
    let c = open()
    table[session] = c
    return c
  }

  func write(_ session: UInt64, _ data: [UInt8]) throws(NodeError) -> UInt32? {
    let c = channel(session)
    guard let w = c.write ?? shared else { throw .unsupported }
    return try w(data)
  }

  func close(_ session: UInt64) {
    if let c = table[session] { table[session] = nil; c.closed() }
  }
}

extension Tree {
  /// A service node that no directory holds, for a protocol of its own (a window's): capabilities for it are minted by `IPCService.mint`.
  public func makeDetached() -> TreeNode {
    enter(); defer { leave() }
    let n = TreeNode(id: UInt64(nodes.count), name: "", kind: .service, parent: 0, content: nil)
    nodes.append(n)
    return n
  }
}
