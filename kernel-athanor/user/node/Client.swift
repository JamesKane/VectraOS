// [BM] Conveniences for Node clients: paths, whole reads, text and listings, each one batch. A path is relative to the client's node
// ("a/b/c"; "" is the node itself), and a batch walks it first. Written for Athanor's sessions; the shape is Croi's `Client.swift`.

import IPC

extension NodeIPC.NodeClient {
  public typealias Failure = IPCError<NodeIPC.NodeError>

  /// What a batch did: every operation's result, and the capability `open` asked for.
  public struct Done: ~Copyable {
    public var results: [NodeIPC.Outcome]
    public var node: Handle?

    /// The node's capability: `open` was asked, so the server owed one.
    public consuming func takeNode() throws(Failure) -> Handle {
      let node = self.node
      switch consume node {
      case .some(let h): return h
      case .none: throw .wire(.unexpectedMessage)
      }
    }
  }

  /// A client of the node a capability names: a session of its own on it.
  public init(capability: consuming Handle) throws(Failure) {
    do throws(Status) {
      let s = try IPCSession.attach(to: capability)
      self.init(session: s)
    } catch { throw .transport(error) }
  }

  /// A client of what a batch opened.
  public init(_ done: consuming Done) throws(Failure) {
    let node = done.node
    switch consume node {
    case .some(let h): try self.init(capability: h)
    case .none: throw .wire(.unexpectedMessage)  // `open` was asked, so the server owed one
    }
  }

  /// Runs `ops`: their results, or the first failure thrown (what the operations before it did is dropped, and so is the capability).
  public mutating func run(_ ops: [NodeIPC.Op], open: Bool = false) throws(Failure) -> Done {
    let reply: NodeIPC.Reply
    do throws(IPCError<Never>) {
      reply = try batch(ops, open: open)
    } catch {
      switch error {
      case .transport(let s): throw .transport(s)
      case .wire(let w): throw .wire(w)
      default: throw .wire(.unexpectedMessage)
      }
    }
    if let failure = reply.failure { throw .remote(failure.error) }
    let node = reply.node
    guard reply.results.count == ops.count, !open || node != nil else { throw .wire(.unexpectedMessage) }
    return Done(results: reply.results, node: node)
  }

  /// The walks that lead to `path`, 16 names each, its "." and ".." resolved by name (`NodeIPC.resolved`).
  public static func walks(_ path: String) -> [NodeIPC.Op] { walks(names: NodeIPC.resolved(NodeIPC.names(path))) }

  /// The walks through `names`, 16 each.
  public static func walks(names all: [String]) -> [NodeIPC.Op] {
    var names = all[...]
    var ops: [NodeIPC.Op] = []
    while !names.isEmpty {
      ops.append(.walk(names: Array(names.prefix(NodeIPC.maxWalk))))
      names = names.dropFirst(NodeIPC.maxWalk)
    }
    return ops
  }

  /// A client of the node at `path`, on a session of its own.
  public mutating func open(_ path: String) throws(Failure) -> NodeIPC.NodeClient {
    try NodeIPC.NodeClient(try run(Self.walks(path), open: true))
  }

  /// The capability for the node at `path`: for a service node, one that speaks its protocol.
  public mutating func capability(_ path: String) throws(Failure) -> Handle {
    let done = try run(Self.walks(path), open: true)
    let node = done.node
    switch consume node {
    case .some(let h): return h
    case .none: throw .wire(.unexpectedMessage)
    }
  }

  /// The qids of the nodes `path` walks through.
  public mutating func walk(_ path: String) throws(Failure) -> [NodeIPC.Qid] {
    var qids: [NodeIPC.Qid] = []
    for r in try run(Self.walks(path)).results { if case .walked(let q) = r { qids += q } }
    return qids
  }

  /// The node's stat.
  public mutating func stat(_ path: String = "", fields: UInt32 = NodeIPC.Fields.all) throws(Failure) -> NodeIPC.Stat {
    guard case .stat(let s)? = try run(Self.walks(path) + [.stat(fields: fields)]).results.last else { throw .wire(.unexpectedMessage) }
    return s
  }

  /// Up to `max` bytes at `offset`.
  public mutating func read(_ path: String = "", offset: UInt64, max: UInt32) throws(Failure) -> [UInt8] {
    guard case .data(let d)? = try run(Self.walks(path) + [.read(offset: offset, max: max)]).results.last else { throw .wire(.unexpectedMessage) }
    return d
  }

  /// Writes `data` at `offset`; how many bytes went.
  @discardableResult
  public mutating func write(_ path: String = "", offset: UInt64, _ data: [UInt8]) throws(Failure) -> UInt32 {
    guard case .wrote(let n)? = try run(Self.walks(path) + [.write(offset: offset, data: data)]).results.last else { throw .wire(.unexpectedMessage) }
    return n
  }

  /// The whole contents, in reads of `maxIO`.
  public mutating func readAll(_ path: String = "") throws(Failure) -> [UInt8] {
    var out: [UInt8] = []
    while true {
      let chunk = try read(path, offset: UInt64(out.count), max: UInt32(NodeIPC.maxIO))
      out += chunk
      if chunk.count < NodeIPC.maxIO { return out }
    }
  }

  /// The contents as text (invalid UTF-8 repaired).
  public mutating func readText(_ path: String = "") throws(Failure) -> String {
    String(decoding: try readAll(path), as: UTF8.self)
  }

  /// Writes `text` at offset 0: for a `ctl` leaf, one command.
  public mutating func writeText(_ text: String, _ path: String = "") throws(Failure) {
    _ = try write(path, offset: 0, Array(text.utf8))
  }

  /// A page of a directory's entries.
  public mutating func readdir(_ path: String = "", cursor: UInt64, max: UInt32, fields: UInt32 = NodeIPC.Fields.all) throws(Failure) -> NodeIPC.DirBatch {
    let done = try run(Self.walks(path) + [.readdir(cursor: cursor, max: max, fields: fields)])
    guard case .dir(let d)? = done.results.last else { throw .wire(.unexpectedMessage) }
    return d
  }

  /// Every entry of a directory.
  public mutating func list(_ path: String = "", fields: UInt32 = NodeIPC.Fields.all) throws(Failure) -> [NodeIPC.Stat] {
    var out: [NodeIPC.Stat] = []
    var cursor: UInt64 = 0
    while true {
      let page = try readdir(path, cursor: cursor, max: 256, fields: fields)
      out += page.entries
      if page.done { return out }
      guard page.next != cursor, !page.entries.isEmpty else { throw .wire(.invalidValue) }
      cursor = page.next
    }
  }

  /// Watches the node: `changed` events on this session from now on, after those since `since` (0: none). The current sequence number.
  public mutating func watch(_ path: String = "", since: UInt64 = 0) throws(Failure) -> UInt64 {
    guard case .watching(let seq)? = try run(Self.walks(path) + [.watch(since: since)]).results.last else { throw .wire(.unexpectedMessage) }
    return seq
  }

  /// Makes `name` in the directory at `path`, and a client of it.
  public mutating func create(_ name: String, kind: NodeIPC.NodeKind, in path: String = "") throws(Failure) {
    _ = try run(Self.walks(path) + [.create(name: name, kind: kind)])
  }

  /// Removes the node at `path`.
  public mutating func remove(_ path: String = "") throws(Failure) {
    _ = try run(Self.walks(path) + [.remove])
  }
}
