// SPDX-License-Identifier: BSD-3-Clause

// A FAT32 volume served as Node (fatfs(4), D186): fs/fat32's Volume over a
// disk's partition, read and written through sd(3)'s `data` file and
// flushed through its unit's `ctl`. Every operation runs on the service's
// one dispatcher thread, so the volume has no lock; a batch that writes
// ends with the volume synced (marked clean, FSInfo current).
//
// A node is a directory or a file named by where its entry is (the
// directory's first cluster and the entry's index): one FatNode for each
// that is open or has been walked to, shared by every channel on it, so
// that one channel's write shows in another's size.

import Fat32
import IPC
import Node
import Sys

/// A directory or file of the volume, shared by the channels on it.
public final class FatNode {
  var entry: Entry
  let parent: FatNode?
  var gone = false

  init(_ entry: Entry, parent: FatNode?) {
    self.entry = entry
    self.parent = parent
  }

  var qid: NodeIPC.Qid { Self.qid(entry) }

  /// A directory is named by its first cluster, a file by where its entry is.
  static func qid(_ entry: Entry) -> NodeIPC.Qid {
    let path: UInt64 =
      entry.isDirectory ? UInt64(entry.firstCluster) | 1 << 56
      : 2 << 56 | UInt64(entry.dir) << 20 | UInt64(entry.slot)
    return NodeIPC.Qid(path: path, version: UInt32(entry.modified.date) << 16 | UInt32(entry.modified.time),
                       kind: entry.isDirectory ? .directory : .file)
  }
}

/// Held by a session's server: when the dispatcher lets the server go, the
/// channel is closed.
final class FatSessionEnd: @unchecked Sendable {
  let service: FatService
  init(_ service: FatService) {
    self.service = service
    service.sessions += 1
  }
  deinit { service.sessions -= 1 }
}

func sameBytes(_ a: [UInt8], _ b: [UInt8]) -> Bool { a.elementsEqual(b) }

func nodeError(_ e: FatError) -> NodeIPC.NodeError {
  switch e {
  case .notFound: .notFound
  case .exists: .exists
  case .notDirectory: .notDirectory
  case .isDirectory: .isDirectory
  case .notEmpty: .notEmpty
  case .badName: .badName
  case .readOnly: .denied
  case .tooBig: .invalid
  case .noSpace, .io, .corrupt, .notFat32, .tooSmall: .io
  }
}

public final class FatService: @unchecked Sendable {
  var volume: Volume<NodeFatDevice>
  let dispatcher: IPCDispatcher
  let writable: Bool
  let device: String
  var nodes: [FatNode] = []
  public internal(set) var root: FatNode!
  var sessions = 0
  var writes = 0
  var failures = 0
  var lastError = ""
  let lock = Lock()
  var shown = ""

  public init(_ volume: consuming Volume<NodeFatDevice>, device: String, dispatcher: IPCDispatcher, writable: Bool) {
    self.volume = volume
    self.dispatcher = dispatcher
    self.writable = writable
    self.device = device
    let r = FatNode(self.volume.root, parent: nil)
    root = r
    nodes.append(r)
    render()
  }

  static func now() -> FatTime { FatTime(unixNanoseconds: Clock.realtime()) }

  /// The status file: the volume and what has happened to it.
  public var status: String { lock.withLock { shown } }

  func render() {
    let label = String(decoding: volume.label, as: UTF8.self)
    let free = (try? volume.freeBytes()) ?? 0
    let text = """
      volume \(label)
      device \(device)
      \(writable ? "read-write" : "read-only")
      mounted \(volume.wasDirty ? "dirty" : "clean")
      sessions \(sessions)
      clusters \(volume.clusterCount) size \(volume.clusterBytes)
      free \(free) of \(volume.totalBytes) bytes
      writes \(writes) failures \(failures)

      """ + (lastError.isEmpty ? "" : "last \(lastError)\n")
    lock.withLock { shown = text }
  }

  // MARK: Nodes

  /// The node for `entry`, found in `parent`: the one already made for it,
  /// or a new one.
  func intern(_ entry: Entry, in parent: FatNode) -> FatNode {
    for n in nodes where !n.gone && n.entry.dir == entry.dir && n.entry.slot == entry.slot { return n }
    let n = FatNode(entry, parent: parent)
    nodes.append(n)
    return n
  }

  func forget(_ node: FatNode) {
    node.gone = true
    nodes.removeAll { $0.gone }
  }

  /// Serves `node` on `channel`.
#if hasFeature(Embedded)
  public func serve(_ channel: consuming Handle, at node: FatNode) throws(Status) {
    try dispatcher.listen(channel) { [self] in node.gone ? nil : served(node) }
  }

  func served(_ node: FatNode) -> IPCServed {
    dispatcher.serving(NodeIPC.NodeServer(impl: FatSession(service: self, node: node, end: FatSessionEnd(self))))
  }
#else
  public func serve(_ channel: consuming Handle, at node: FatNode) throws(Status) {
    let session = FatSession(service: self, node: node, end: FatSessionEnd(self))
    try dispatcher.add(NodeIPC.NodeServer(channel: channel, impl: session))
  }
#endif

  /// A channel to `node`.
  func open(_ node: FatNode) throws(NodeError) -> Handle {
    do throws(Status) {
#if hasFeature(Embedded)
      return try dispatcher.connect(served(node)) { [self] in node.gone ? nil : served(node) }
#else
      let ends = try Channel.create()
      try serve(ends.b, at: node)
      return ends.a
#endif
    } catch {
      throw .io
    }
  }

  func live(_ node: FatNode) throws(NodeError) -> FatNode {
    guard !node.gone else { throw .notFound }
    return node
  }

  func fail(_ e: FatError) -> NodeError {
    failures += 1
    lastError = e.text
    return nodeError(e)
  }

  // MARK: What a batch does

  func walk(_ names: [String], from start: FatNode) throws(NodeError) -> ([NodeIPC.Qid], FatNode) {
    guard names.count <= NodeIPC.maxWalk else { throw .tooManyNames }
    var at = try live(start)
    var qids: [NodeIPC.Qid] = []
    for name in names {
      guard NodeIPC.isValidName(name) else { throw .badName }
      guard at.entry.isDirectory else { throw .notDirectory }
      let found: Entry?
      do throws(FatError) { found = try volume.lookup(at.entry, Array(name.utf8)) } catch { throw fail(error) }
      guard let found else { throw .notFound }
      at = intern(found, in: at)
      qids.append(at.qid)
    }
    return (qids, at)
  }

  func stat(_ node: FatNode, _ fields: UInt32) throws(NodeError) -> NodeIPC.Stat {
    let n = try live(node)
    return Self.stat(n.entry, qid: n.qid, fields)
  }

  static func stat(_ e: Entry, qid: NodeIPC.Qid, _ fields: UInt32) -> NodeIPC.Stat {
    NodeIPC.Stat(
      qid: qid, name: e.isRoot ? "" : String(decoding: e.name, as: UTF8.self),
      size: fields & NodeIPC.Fields.size != 0 ? UInt64(e.size) : 0,
      modified: fields & NodeIPC.Fields.modified != 0 ? e.modified.unixNanoseconds() : 0, attributes: [])
  }

  func readdir(_ node: FatNode, cursor: UInt64, max: UInt32, fields: UInt32) throws(NodeError) -> NodeIPC.DirBatch {
    let n = try live(node)
    guard n.entry.isDirectory else { throw .notDirectory }
    let all: [Entry]
    do throws(FatError) { all = try volume.list(n.entry) } catch { throw fail(error) }
    var out: [NodeIPC.Stat] = []
    var i = Int(clamping: cursor)
    var bytes = 0
    while i < all.count, out.count < Swift.max(1, Swift.min(Int(max), 256)), bytes < 32_768 {
      let e = all[i]
      let s = Self.stat(e, qid: FatNode.qid(e), fields)
      bytes += 64 + s.name.utf8.count
      out.append(s)
      i += 1
    }
    return NodeIPC.DirBatch(entries: out, next: UInt64(i), done: i >= all.count)
  }

  func read(_ node: FatNode, offset: UInt64, max: UInt32) throws(NodeError) -> [UInt8] {
    let n = try live(node)
    guard !n.entry.isDirectory else { throw .isDirectory }
    do throws(FatError) {
      return try volume.read(&n.entry, offset: offset, count: Swift.min(Int(max), NodeIPC.maxIO))
    } catch {
      throw fail(error)
    }
  }

  func write(_ node: FatNode, offset: UInt64, _ data: [UInt8]) throws(NodeError) -> UInt32 {
    let n = try live(node)
    guard writable else { throw .denied }
    guard !n.entry.isDirectory else { throw .isDirectory }
    guard data.count <= NodeIPC.maxIO else { throw .invalid }
    do throws(FatError) { try volume.write(&n.entry, offset: offset, data, now: Self.now()) } catch { throw fail(error) }
    writes += 1
    return UInt32(data.count)
  }

  func create(in node: FatNode, _ name: String, kind: NodeIPC.NodeKind) throws(NodeError) -> FatNode {
    let dir = try live(node)
    guard writable else { throw .denied }
    guard NodeIPC.isValidName(name) else { throw .badName }
    guard dir.entry.isDirectory else { throw .notDirectory }
    guard kind != .service else { throw .unsupported }
    do throws(FatError) {
      let e = try volume.create(dir.entry, Array(name.utf8), directory: kind == .directory, now: Self.now())
      writes += 1
      return intern(e, in: dir)
    } catch {
      throw fail(error)
    }
  }

  func remove(_ node: FatNode) throws(NodeError) {
    let n = try live(node)
    guard writable else { throw .denied }
    guard n.parent != nil else { throw .denied }
    do throws(FatError) { try volume.remove(n.entry) } catch { throw fail(error) }
    writes += 1
    forget(n)
  }

  func wstat(_ node: FatNode, _ change: NodeIPC.Wstat) throws(NodeError) {
    let n = try live(node)
    guard writable else { throw .denied }
    if let name = change.name, !NodeIPC.isValidName(name) { throw .badName }
    if change.name != nil || change.modified != nil { guard n.parent != nil else { throw .denied } }
    if change.size != nil { guard !n.entry.isDirectory else { throw .isDirectory } }
    do throws(FatError) {
      if let size = change.size { try volume.resize(&n.entry, to: size, now: Self.now()) }
      if let name = change.name, !sameBytes(Array(name.utf8), n.entry.name) {
        try volume.rename(&n.entry, to: Array(name.utf8), now: Self.now())
      }
      if let modified = change.modified {
        try volume.setModified(&n.entry, FatTime(unixNanoseconds: modified))
      }
    } catch {
      throw fail(error)
    }
    writes += 1
  }

  /// A batch that wrote is ended with the volume synced.
  func settle() throws(NodeError) {
    guard writable else { return }
    do throws(FatError) { try volume.sync() } catch { throw fail(error) }
    render()
  }
}

struct FatSession: NodeIPC.NodeHandler {
  let service: FatService
  let node: FatNode
  let end: FatSessionEnd

  mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply { run(ops, open: open) }

  mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead { NodeIPC.Ahead(run(ops, open: true)) }

  func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    throw .unsupported
  }

  func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    throw .unsupported
  }

  func clunk(_ fids: [UInt32]) throws(NodeError) { throw .unsupported }

  func clone(_ channel: consuming Handle) { _ = try? service.serve(channel, at: node) }

  mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) { throw .unsupported }

  func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory { throw .unsupported }

  func wstat(_ change: NodeIPC.Wstat) throws(NodeError) {
    try service.wstat(node, change)
    try service.settle()
  }

  func failed(_ results: [NodeIPC.Outcome], _ index: Int, _ error: NodeError) -> NodeIPC.Reply {
    NodeIPC.Reply(results: results, failure: NodeIPC.Failure(index: UInt32(index), code: error.rawValue), node: nil)
  }

  mutating func run(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    var results: [NodeIPC.Outcome] = []
    guard ops.count <= NodeIPC.maxOps else { return failed(results, 0, .tooManyOps) }
    var at = node
    var wrote = false
    var index = 0
    while index < ops.count {
      do throws(NodeError) {
        switch ops[index] {
        case .walk(let names):
          let (qids, end) = try service.walk(names, from: at)
          results.append(.walked(qids))
          at = end
        case .stat(let fields):
          results.append(.stat(try service.stat(at, fields)))
        case .readdir(let cursor, let max, let fields):
          results.append(.dir(try service.readdir(at, cursor: cursor, max: max, fields: fields)))
        case .read(let offset, let max):
          results.append(.data(try service.read(at, offset: offset, max: max)))
        case .write(let offset, let data):
          wrote = true
          results.append(.wrote(try service.write(at, offset: offset, data)))
        case .watch:
          throw .unsupported
        case .create(let name, let kind):
          wrote = true
          at = try service.create(in: at, name, kind: kind)
          results.append(.created(at.qid))
        case .remove:
          wrote = true
          try service.remove(at)
          results.append(.removed)
        }
      } catch {
        if wrote { _ = try? service.settle() }
        return failed(results, index, error)
      }
      index += 1
    }
    if wrote {
      do throws(NodeError) { try service.settle() } catch {
        return failed(results, ops.count - 1, error)
      }
    }
    guard open else { return NodeIPC.Reply(results: results, failure: nil, node: nil) }
    do throws(NodeError) {
      return NodeIPC.Reply(results: results, failure: nil, node: try service.open(try service.live(at)))
    } catch {
      return failed(results, ops.count, error)
    }
  }
}
