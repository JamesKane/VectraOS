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

/// What a stream leaf does: a read takes what is there (nil: nothing yet, the read waits; empty: the end), a write says how many bytes went (nil: none can, the write waits). `session` is the session the call came on.
public final class StreamSource {
  let take: (UInt64, Int) throws(NodeIPC.NodeError) -> [UInt8]?
  let write: ((UInt64, [UInt8]) throws(NodeIPC.NodeError) -> UInt32?)?
  public init(take: @escaping (UInt64, Int) throws(NodeIPC.NodeError) -> [UInt8]?, write: ((UInt64, [UInt8]) throws(NodeIPC.NodeError) -> UInt32?)? = nil) {
    self.take = take; self.write = write
  }
}

/// A call held at a stream.
struct StreamWait {
  var session: UInt64
  var node: UInt64
  var max: Int
  var data: [UInt8]
  var isWrite: Bool
  var armed: Bool
}

public final class TreeNode {
  public let id: UInt64
  public var name: String
  public let kind: NodeIPC.NodeKind
  public var children: [TreeNode] = []
  public var content: (() -> [UInt8])?
  /// A device's bytes: `ranged` gives up to `count` bytes at an offset (nil: an error), `deviceSize` its size. For a file too big to hold whole.
  public var ranged: ((UInt64, Int) -> [UInt8]?)?
  public var deviceSize: (() -> UInt64)?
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
  var stream: StreamSource?
  /// A protocol other than Node a session on this node speaks (0: Node): a service the server routes by.
  public var tag: UInt64 = 0
  /// Called for a directory before a batch walks into it or lists it: it puts its entries right.
  var refresher: ((TreeView) -> Void)?
  /// A session attached at this node, and one that ended there.
  var onAttach: ((UInt64) -> Void)?
  var onDetach: ((UInt64) -> Void)?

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
  /// Guards the tree: a request runs under it, and so does anything that changes its shape. Closures a leaf runs hold it, so they may not call a tree method that takes it again.
  public let lock = Lock()
  func enter() { lock.lock() }
  func leave() { lock.unlock() }
  /// Guards the watchers and the change log, so a thread that holds another lock may still call `touch`.
  let watchLock = Lock()
  /// Calls held at streams, for the server to answer when `ready` says so.
  public let deferral = IPCDeferral()
  var waits: [StreamWait] = []
  let waitLock = Lock()
  /// Called with a session id when it ends (per-session state of a leaf).
  public var sessionHooks: [(UInt64) -> Void] = []
  /// The node a closed client capability last named, for `lastClosed` (a server that waits for its client to let go).
  public private(set) var lastClosed: UInt64 = 0

  /// The queue pairs attached (Bulk.swift), by the session whose channel they serve; those ended, until their thread is gone; and what
  /// the ended ones did.
  var rings: [(session: UInt64, server: NodeBulkServer)] = []
  var retired: [NodeBulkServer] = []
  var ringsServed = 0
  var ringsPeakReady = 0
  let ringLock = Lock()

  /// How many calls are held at streams.
  public var heldCount: Int { waitLock.lock(); defer { waitLock.unlock() }; return waits.count }

  public init() { nodes.append(TreeNode(id: 0, name: "", kind: .directory, parent: 0, content: nil)) }

  public var root: TreeNode { nodes[0] }

  func add(_ n: TreeNode, to parent: TreeNode) {
    nodes.append(n); parent.children.append(n)
    parent.version &+= 1
    changed(.created, node: parent.id, name: n.name)
  }

  @discardableResult
  public func directory(_ name: String, in parent: TreeNode) -> TreeNode {
    enter(); defer { leave() }
    return makeDirectory(name, in: parent)
  }

  func makeDirectory(_ name: String, in parent: TreeNode) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .directory, parent: parent.id, content: nil)
    add(n, to: parent)
    return n
  }

  @discardableResult
  public func file(_ name: String, in parent: TreeNode, _ content: @escaping () -> [UInt8]) -> TreeNode {
    enter(); defer { leave() }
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
    enter(); defer { leave() }
    return makeBytes(name, in: parent, initial)
  }

  func makeBytes(_ name: String, in parent: TreeNode, _ initial: [UInt8] = []) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: nil)
    n.stored = initial; n.isStored = true
    n.content = { n.stored }
    add(n, to: parent)
    return n
  }

  /// A Memory leaf: `memory(executable:)` on it gives a read-only copy of `handle`; `size` bytes are the file's.
  @discardableResult
  public func memory(_ name: String, in parent: TreeNode, handle: consuming Handle, size: UInt64) -> TreeNode {
    enter(); defer { leave() }
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: nil)
    n.memory = HeldHandle(handle); n.memorySize = size
    add(n, to: parent)
    return n
  }

  /// A service leaf: opening it gives `endpoint` (a copy that calls), or with none, a capability for this server's own endpoint bound to the node.
  @discardableResult
  public func service(_ name: String, in parent: TreeNode, endpoint: consuming Handle? = nil) -> TreeNode {
    enter(); defer { leave() }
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
    enter(); defer { leave() }
    removeLocked(n)
  }

  func removeLocked(_ n: TreeNode) {
    guard n.id != 0, !n.gone else { return }
    for c in n.children { removeLocked(c) }
    n.gone = true
    let p = nodes[Int(n.parent)]
    var i = 0
    while i < p.children.count { if p.children[i] === n { p.children.remove(at: i); break }; i += 1 }
    p.version &+= 1
    n.memory = nil; n.endpoint = nil
    changed(.removed, node: p.id, name: n.name)
  }

  func changed(_ kind: NodeIPC.ChangeKind, node: UInt64, name: String) {
    watchLock.lock(); defer { watchLock.unlock() }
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
  /// The session that was bound to `node` ended: its fids and watches go, and the node hears.
  public func sessionEnded(_ session: UInt64, node: UInt64) {
    if node < UInt64(nodes.count) { nodes[Int(node)].onDetach?(session) }
    sessionEnded(session)
  }

  /// A session attached at `node`.
  public func sessionAttached(_ session: UInt64, node: UInt64) {
    if node < UInt64(nodes.count) { nodes[Int(node)].onAttach?(session) }
  }

  public func sessionEnded(_ session: UInt64) {
    endRing(session: session)
    var i = 0
    while i < fidSessions.count {
      if fidSessions[i] == session { fidSessions.remove(at: i); fidNumbers.remove(at: i); fidNodes.remove(at: i) } else { i += 1 }
    }
    watchLock.lock()
    i = 0
    while i < watchSessions.count {
      if watchSessions[i] == session { watchSessions.remove(at: i); watchNodes.remove(at: i) } else { i += 1 }
    }
    watchLock.unlock()
    waitLock.lock()
    i = 0
    while i < waits.count { if waits[i].session == session { waits.remove(at: i) } else { i += 1 } }
    waitLock.unlock()
    deferral.drop(session: session)
    for hook in sessionHooks { hook(session) }
  }

  /// A stream leaf: reads and writes wait for it (`ready`).
  @discardableResult
  public func stream(_ name: String, in parent: TreeNode, _ source: StreamSource) -> TreeNode {
    let n = TreeNode(id: UInt64(nodes.count), name: name, kind: .file, parent: parent.id, content: nil)
    n.stream = source
    enter(); add(n, to: parent); leave()
    return n
  }

  /// A status answered on change: each session that reads it gets `text` at once, then a read waits until `text` differs from what that session read last.
  @discardableResult
  public func changing(_ name: String, in parent: TreeNode, _ text: @escaping () -> String) -> TreeNode {
    let seen = SessionTable<[UInt8]>()
    sessionHooks.append { seen.forget($0) }
    return stream(name, in: parent, StreamSource(take: { session, max in
      let now = Array(text().utf8)
      if let last = seen[session], last == now { return nil }
      seen[session] = now
      return Array(now.prefix(max))
    }))
  }

  /// The stream at `node` may have bytes for its waiting readers, or room for its waiting writers: each held call tries again, in the order it came. Any thread may call it.
  public func ready(_ node: TreeNode) {
    var i = 0
    while true {
      waitLock.lock()
      while i < waits.count, !(waits[i].node == node.id && waits[i].armed) { i += 1 }
      guard i < waits.count else { waitLock.unlock(); return }
      let w = waits[i]
      waitLock.unlock()
      if answer(w, node) { waitLock.lock(); var j = 0; while j < waits.count { if waits[j].session == w.session { waits.remove(at: j); break }; j += 1 }; waitLock.unlock() } else { i += 1 }
    }
  }

  /// Tries to answer a held call; true if it was answered (or its session is gone).
  func answer(_ w: StreamWait, _ node: TreeNode) -> Bool {
    guard let source = node.stream, !node.gone else { return true }
    let reply: NodeIPC.Reply
    do throws(NodeIPC.NodeError) {
      if w.isWrite {
        guard let write = source.write else { throw .unsupported }
        guard let n = try write(w.session, w.data) else { return false }
        reply = NodeIPC.Reply(results: [.wrote(n)], failure: nil, node: nil)
      } else {
        guard let bytes = try source.take(w.session, w.max) else { return false }
        reply = NodeIPC.Reply(results: [.data(bytes)], failure: nil, node: nil)
      }
    } catch {
      reply = NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: error.rawValue), node: nil)
    }
    guard let parked = deferral.take(session: w.session) else { return false }
    if let message = try? NodeIPC._reply_Node_batch(reply, to: parked.header) { try? parked.answer(message) }
    return true
  }

  /// Arms the calls held during the request just served (the server's `ipcAfterServe`), and tries them once: what they wait for may have come meanwhile.
  public func commitWaits() {
    waitLock.lock()
    var fresh: [StreamWait] = []
    var i = 0
    while i < waits.count { if !waits[i].armed { waits[i].armed = true; fresh.append(waits[i]) }; i += 1 }
    waitLock.unlock()
    for w in fresh where w.node < UInt64(nodes.count) { ready(nodes[Int(w.node)]) }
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
    if let size = n.deviceSize { return size() }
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
          if let refresh = node.refresher { refresh(TreeView(tree: self, base: node, locking: false)) }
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
        if let refresh = here.refresher { refresh(TreeView(tree: self, base: here, locking: false)) }
        var entries: [NodeIPC.Stat] = []
        var at = Int(cursor)
        while at < here.children.count, entries.count < Int(max) { entries.append(stat(here.children[at], fields)); at += 1 }
        results.append(.dir(NodeIPC.DirBatch(entries: entries, next: UInt64(at), done: at >= here.children.count)))
      case .read(let offset, let max):
        guard here.kind != .directory else { return (results, fail(.isDirectory), current) }
        if let source = here.stream {
          do throws(NodeIPC.NodeError) { results.append(.data(try source.take(ipcCurrent.session, Swift.min(Int(max), NodeIPC.maxIO)) ?? [])) } catch { return (results, fail(error), current) }     // not the call that begins a batch: what is there, maybe nothing
          index += 1
          continue
        }
        if let ranged = here.ranged {
          guard let bytes = ranged(offset, Swift.min(Int(max), NodeIPC.maxIO)) else { return (results, fail(.invalid), current) }
          results.append(.data(bytes))
          index += 1
          continue
        }
        guard let content = here.content else { return (results, fail(.unsupported), current) }
        let bytes = content()
        let start = Swift.min(Int(offset), bytes.count)
        let end = Swift.min(start + Swift.min(Int(max), NodeIPC.maxIO), bytes.count)
        results.append(.data(Array(bytes[start..<end])))
      case .write(let offset, let data):
        guard here.kind != .directory else { return (results, fail(.isDirectory), current) }
        if let source = here.stream {
          guard let write = source.write else { return (results, fail(.unsupported), current) }
          do throws(NodeIPC.NodeError) { results.append(.wrote(try write(ipcCurrent.session, data) ?? 0)) } catch { return (results, fail(error), current) }
          index += 1
          continue
        }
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
          watchLock.lock(); defer { watchLock.unlock() }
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
        case .file: made = makeBytes(name, in: here)
        case .directory: made = makeDirectory(name, in: here); made.creatable = true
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
        removeLocked(here)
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
    tree.enter(); defer { tree.leave() }
    if let held = tree.streamIO(ops, from: ipcCurrent.node) { return held }
    let r = tree.run(ops, from: ipcCurrent.node)
    return reply(r, open: open, ops: ops.count)
  }

  /// The reply to a batch: with `open`, a capability for the node it ended at (for a service node of another endpoint, a copy of that).
  func reply(_ r: (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64), open: Bool, ops: Int) -> NodeIPC.Reply {
    if open && r.failure == nil {
      let n = tree.nodes[Int(r.current)]
      if n.kind == .service, let e = n.endpoint {
        guard let cap = try? e.handle.duplicate(Rights.call | Rights.grant) else {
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



  /// Serves a queue pair for the node this channel is on, for a file's bytes (D103): reads and writes at offsets, on a thread of the pair's own.
  public mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) -> NodeIPC.Bulk {
    try tree.attachRing(bulk, session: ipcCurrent.session, node: ipcCurrent.node)
  }

  public mutating func memory(executable: Bool) throws(NodeIPC.NodeError) -> NodeIPC.Memory {
    tree.enter(); defer { tree.leave() }
    let n = tree.nodes[Int(ipcCurrent.node)]
    guard let held = n.memory, !n.gone else { throw .unsupported }
    if executable { throw .denied }
    guard let copy = try? held.handle.duplicate(Rights.mapRead | Rights.inspect | Rights.grant) else { throw .io }
    return NodeIPC.Memory(vmo: copy, size: n.memorySize)
  }

  public mutating func wstat(_ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) {
    tree.enter(); defer { tree.leave() }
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
    tree.enter(); defer { tree.leave() }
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
    tree.enter(); defer { tree.leave() }
    try self.clunkLocked(clunk)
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
    tree.enter(); defer { tree.leave() }
    try self.clunkLocked(clunk)
    guard let i = tree.fid(ipcCurrent.session, fid) else { throw .notFound }
    for op in ops { if case .watch = op { throw .unsupported } }
    if let held = tree.streamIO(ops, from: tree.fidNodes[i]) { return held }
    let r = tree.run(ops, from: tree.fidNodes[i])
    return reply(r, open: open, ops: ops.count)
  }

  public mutating func clunk(_ fids: [UInt32]) throws(NodeIPC.NodeError) {
    tree.enter(); defer { tree.leave() }
    try clunkLocked(fids)
  }

  mutating func clunkLocked(_ fids: [UInt32]) throws(NodeIPC.NodeError) {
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

/// Per-session state of a leaf: a value for each session that has one, forgotten when the session ends (`Tree.sessionHooks`).
public final class SessionTable<Value> {
  var sessions: [UInt64] = []
  var values: [Value] = []
  let lock = Lock()
  public init() {}

  public subscript(session: UInt64) -> Value? {
    get {
      lock.lock(); defer { lock.unlock() }
      var i = 0
      while i < sessions.count { if sessions[i] == session { return values[i] }; i += 1 }
      return nil
    }
    set {
      lock.lock(); defer { lock.unlock() }
      var i = 0
      while i < sessions.count { if sessions[i] == session { break }; i += 1 }
      if let v = newValue {
        if i < sessions.count { values[i] = v } else { sessions.append(session); values.append(v) }
      } else if i < sessions.count {
        sessions.remove(at: i); values.remove(at: i)
      }
    }
  }

  public func forget(_ session: UInt64) { self[session] = nil }
}

extension Tree {
  /// A batch of one read or write at a stream, as the call that begins it: the bytes if the stream has them, else the call is held (the reply returned is then not sent) until `ready`. nil for any other batch.
  func streamIO(_ ops: [NodeIPC.Op], from start: UInt64) -> NodeIPC.Reply? {
    guard ops.count == 1, start < UInt64(nodes.count) else { return nil }
    let node = nodes[Int(start)]
    guard let source = node.stream, !node.gone else { return nil }
    let session = ipcCurrent.session
    func failed(_ e: NodeIPC.NodeError) -> NodeIPC.Reply { NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: e.rawValue), node: nil) }
    switch ops[0] {
    case .read(_, let max):
      let n = Swift.min(Int(max), NodeIPC.maxIO)
      do throws(NodeIPC.NodeError) {
        if let bytes = try source.take(session, n) { return NodeIPC.Reply(results: [.data(bytes)], failure: nil, node: nil) }
      } catch { return failed(error) }
      return hold(StreamWait(session: session, node: start, max: n, data: [], isWrite: false, armed: false))
    case .write(_, let data):
      guard let write = source.write else { return failed(.unsupported) }
      do throws(NodeIPC.NodeError) {
        if let n = try write(session, data) { return NodeIPC.Reply(results: [.wrote(n)], failure: nil, node: nil) }
      } catch { return failed(error) }
      return hold(StreamWait(session: session, node: start, max: 0, data: data, isWrite: true, armed: false))
    default: return nil
    }
  }

  func hold(_ w: StreamWait) -> NodeIPC.Reply {
    guard deferral.hold() != nil else { return NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.io.rawValue), node: nil) }
    waitLock.lock(); waits.append(w); waitLock.unlock()
    return NodeIPC.Reply(results: [], failure: nil, node: nil)
  }
}
