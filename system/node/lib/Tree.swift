// SPDX-License-Identifier: BSD-3-Clause

// The SDK helper that publishes a tree over Node (architecture §4, the
// equivalent of lib9p's in-memory file tree). A service builds the tree,
// with text leaves for `status` and `ctl`, and serves channels to it:
//
//     let dispatcher = try IPCDispatcher()
//     let tree = NodeTree(dispatcher: dispatcher)
//     tree.text("status") { "running \(jobs) jobs\n" }
//     tree.text("ctl", read: { "" }, write: { command throws(NodeIPC.NodeError) in try run(command) })
//     tree.service("device") { channel in try serveDevice(channel) }
//     try tree.serve(channel)
//     try dispatcher.run()
//
// Batches are served on the dispatcher's thread, an operation at a time on
// a current node (D64); one that walks into another service's node (a
// mount) hands it the rest of the batch. The service may change the tree
// from any thread; watchers hear of it. Names are compared as bytes
// (NodeIPC.same).

import IPC

public typealias NodeError = NodeIPC.NodeError

/// What the clients of one directory a service lets them create in have made
/// (an env group's, a mount's): the nodes standing, against `NodeTree.maxClientNodes`.
final class ClientQuota: @unchecked Sendable {
  var nodes = 0
}

/// A node of a NodeTree.
public final class TreeNode: @unchecked Sendable {
  enum Content {
    case directory(allowsCreate: Bool)
    case bytes([UInt8], writable: Bool)
    case text(read: @Sendable () -> String, write: (@Sendable (String) throws(NodeError) -> Void)?)
    /// Another service's node: a batch that walks into it goes on there.
    case remote(Remote)
    /// A file whose contents are a VMO's first bytes (a boot image's file):
    /// read by mapping it, and given as memory as it is.
    case memory(Backing)
    /// Bytes the service holds elsewhere (a disk's), read and written at
    /// their offsets.
    case device(NodeDevice)
    /// A typed protocol: opening it gets a channel `connect` serves.
    case service(connect: (consuming Handle) throws(Status) -> Void)
    /// Bytes that come and go: a read waits for them (D84, Stream.swift).
    case stream(NodeStream)
  }

  public internal(set) var name: String
  let path: UInt64
  var version: UInt32 = 0
  var content: Content
  /// Strong: Embedded Swift has no weak references. The cycle with
  /// `children` is broken when the node leaves the tree (removeLocked) or
  /// the tree goes (NodeTree's deinit).
  var parent: TreeNode?
  var children: [TreeNode] = []
  var modified = realtime()
  var attributes: [NodeIPC.Attribute] = []
  /// Made by a client, so a client may remove it.
  var removable = false
  /// On a directory a service made and clients create in: what they made under it.
  var quota: ClientQuota?
  /// On such a directory: the most a file made under it may hold.
  var clientFile = NodeTree.maxClientFile
  var detached = false
  var watchers: [Watcher] = []
  /// A stream's sessions holding reads on it.
  var waiting: [SessionState] = []
  /// The last changes watchers heard, for watch(since:); `lostThrough` is
  /// the newest one dropped from it.
  var log: [NodeIPC.Change] = []
  var lostThrough: UInt64 = 0
  /// A directory whose entries come and go (/proc's): run, outside the
  /// tree's lock, before a walk passes through it and before a listing
  /// of it starts, to bring its children up to date.
  var refresh: (@Sendable () -> Void)?

  init(name: String, path: UInt64, content: Content) {
    self.name = name
    self.path = path
    self.content = content
  }

  var kind: NodeIPC.NodeKind {
    switch content {
    case .directory, .remote: .directory
    case .bytes, .text, .memory, .device, .stream: .file
    case .service: .service
    }
  }
  var qid: NodeIPC.Qid { NodeIPC.Qid(path: path, version: version, kind: kind) }

  /// The child called `name`, if there is one.
  func child(_ name: some StringProtocol) -> TreeNode? {
    children.first { $0.name.utf8.elementsEqual(name.utf8) }
  }
}

/// What a device node does: its length, and its bytes at their offsets.
/// `size` is asked with the tree locked, so it must not touch the tree; the
/// others run on the tree's dispatcher.
final class NodeDevice: @unchecked Sendable {
  let size: () -> UInt64
  let read: (_ offset: UInt64, _ max: Int) throws(NodeError) -> [UInt8]
  let write: ((_ offset: UInt64, _ data: [UInt8]) throws(NodeError) -> Void)?

  init(size: @escaping () -> UInt64, read: @escaping (UInt64, Int) throws(NodeError) -> [UInt8],
       write: ((UInt64, [UInt8]) throws(NodeError) -> Void)?) {
    self.size = size
    self.read = read
    self.write = write
  }
}

/// A channel to another service's node, which a tree forwards batches to.
final class Remote: @unchecked Sendable {
  let mutex = Lock()
  var client: NodeIPC.NodeClient
  /// Whether the node goes when the other service does (a post on a
  /// board), or stays to be given a new channel (a launcher's /svc).
  let removeWhenGone: Bool

  init(_ channel: consuming Handle, removeWhenGone: Bool) {
    client = NodeIPC.NodeClient(channel: channel)
    self.removeWhenGone = removeWhenGone
  }

  /// Runs a batch at the remote node, one caller at a time.
  func batch(_ ops: [NodeIPC.Op], open: Bool) throws(IPCError<Never>) -> NodeIPC.Reply {
    mutex.lock()
    defer { mutex.unlock() }
    return try client.batch(ops, open: open)
  }

  /// `body` on the dispatcher's thread, once the other service is gone: the watch's id.
#if hasFeature(Embedded) || VECTRAOS
  func watchEnd(on dispatcher: IPCDispatcher, _ body: @escaping () -> Bool) throws(Status) -> UInt64 {
    try client.connection.attach()
    return try dispatcher.watch(observing: client.connection.signal.raw, signals: IPCSession.ended) { _ in body() }
  }
#else
  func watchEnd(on dispatcher: IPCDispatcher, _ body: @escaping () -> Bool) throws(Status) -> UInt64 {
    try dispatcher.watch(observing: client.connection.channel.raw, signals: Signals.peerClosed) { _ in body() }
  }
#endif

  /// Forwarded batches waiting for the forwarding thread, in order, and
  /// whether it runs (D135).
  let jobsLock = Lock()
  var jobs: [@Sendable () -> Void] = []
  var forwarding = false

  /// Runs `job` on the remote's own forwarding thread, after those before
  /// it, so the tree's dispatcher doesn't wait for the other service
  /// (D135). The thread is made when a batch comes and none runs, and
  /// ends when none waits; if none can be made, the jobs run here.
  func forward(_ job: @escaping @Sendable () -> Void) {
    let start = jobsLock.withLock { () -> Bool in
      jobs.append(job)
      guard !forwarding else { return false }
      forwarding = true
      return true
    }
    guard start else { return }
    // Its handle is closed here: one kept for each batch fills this program's table.
    do throws(Status) { _ = try Thread.spawn { [self] in runJobs() } } catch { runJobs() }
  }

  /// Runs the waiting jobs in order until none is left.
  func runJobs() {
    while let next = jobsLock.withLock({ () -> (@Sendable () -> Void)? in
      guard !jobs.isEmpty else {
        forwarding = false
        return nil
      }
      return jobs.removeFirst()
    }) {
      next()
    }
  }
}

/// A memory file's VMO, the tree's: its first `size` bytes are the file,
/// and `executable` says whether it may be given to run. A writable one
/// is mapped once and written in place: a disk's, whose size is fixed, or
/// a growable one (a staged image's), which is as long as its highest
/// write, up to its VMO's `capacity`, and cut by wstat.
@safe public final class Backing: @unchecked Sendable {
  let vmo: Handle
  let capacity: UInt64
  let executable: Bool
  /// A writable file's whole VMO, mapped, and where.
  let mapped: Mapping?
  let mappedBase: UnsafeMutableRawPointer?
  let writable: Bool
  let growable: Bool
  /// A device's pages (`init(window:)`), given to read and write.
  var isWindow = false
  /// Bytes mapped here for good (`init(at:)`), and their copy.
  var isPart = false
  var copy: Handle?
  /// Whether their copy may run, and that one: sealed, made for the first that asks to run it.
  var runs = false
  var code: Handle?
  let lock = Lock()
  /// A growable file's length.
  var length: UInt64
  /// A read-only file's whole VMO, mapped read only at its first read and
  /// kept: a read mapped and unmapped its pages each time (D103).
  var view: Mapping?
  var viewBase: UnsafeMutableRawPointer?

  /// Its length now.
  var size: UInt64 { growable ? lock.withLock { length } : capacity }

  init(_ vmo: consuming Handle, size: UInt64, executable: Bool) {
    self.vmo = vmo
    capacity = size
    length = size
    self.executable = executable
    mapped = nil
    unsafe mappedBase = nil
    writable = false
    growable = false
  }

#if hasFeature(Embedded) || VECTRAOS
  /// A window over a device's pages: mapped by its clients only.
  init(window: consuming Handle, size: UInt64) {
    vmo = window
    capacity = size
    length = size
    executable = false
    mapped = nil
    unsafe mappedBase = nil
    writable = false
    growable = false
    isWindow = true
  }
#endif

#if hasFeature(Embedded) || VECTRAOS
  /// Bytes that are mapped here for good, read where they are. The kernel has
  /// no memory over a part of another's, so what a client is given is a
  /// copy, made for the first that asks and kept; with `runs`, one that
  /// may run for a client that asks for that (this program's MINT_EXEC).
   init(at base: UnsafeRawPointer, size: UInt64, runs: Bool) {
    vmo = Handle(raw: 0)
    capacity = size
    length = size
    executable = false
    mapped = nil
    unsafe mappedBase = UnsafeMutableRawPointer(mutating: base)
    writable = false
    growable = false
    isPart = true
    self.runs = runs
  }

  /// The copy, made if there is none yet.
  func shareCopy(executable: Bool) throws(Status) -> Handle {
    lock.lock()
    defer { lock.unlock() }
    if executable {
      guard runs, capacity > 0 else { throw .noRights }
      if code == nil { code = unsafe try Sys.Memory.runnable(copying: mappedBase!, length: capacity) }
    }
    if code != nil { return try NodeMemory.share(code!, executable: executable) }
    if copy == nil {
      let made = try NodeMemory.create(size: Swift.max(Int(capacity), 1))
      if capacity > 0 {
        let m = try NodeMemory.map(made, length: Int(capacity))
        unsafe m.address.copyMemory(from: mappedBase!, byteCount: Int(capacity))
      }
      copy = consume made
    }
    return try NodeMemory.share(copy!, executable: false)
  }
#endif

  /// A writable one, which can't run: `size` bytes, or with `growable`,
  /// none yet and up to `size`.
  init(writable vmo: consuming Handle, size: UInt64, growable: Bool = false) throws(Status) {
    let m = try NodeMemory.map(vmo, length: Int(size))
    unsafe mappedBase = unsafe m.address
    mapped = consume m
    writable = true
    self.growable = growable
    self.vmo = vmo
    capacity = size
    length = growable ? 0 : size
    executable = false
  }

  /// A growable file cut (or grown, with zeros) to `size`.
  func resize(_ size: UInt64) throws(NodeError) {
    guard growable else { throw .unsupported }
    guard size <= capacity else { throw .invalid }
    lock.withLock {
      if size > length { zeroLocked(length, size) }
      length = size
    }
  }

  /// Zeros [from, to) of a growable file's VMO (under the lock).
  func zeroLocked(_ from: UInt64, _ to: UInt64) {
    guard to > from else { return }
    mapped?.write([UInt8](repeating: 0, count: Int(to - from)), at: Int(from))
  }

  /// `max` bytes from `offset`, at most to its end.
  func read(offset: UInt64, max: Int) throws(NodeError) -> [UInt8] {
    guard offset < size else { return [] }
    let end = Swift.min(Int(size), Int(offset) + max)
    let base = unsafe try address()
    return unsafe Array(UnsafeRawBufferPointer(start: base + Int(offset), count: end - Int(offset)))
  }

  /// Copies up to `buffer.count` bytes from `offset` into `buffer`, at most
  /// to its end: how many. A ring's read, with no array between (D103).
  func read(offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(NodeError) -> Int {
    guard offset < size else { return 0 }
    let n = Swift.min(Int(size - offset), buffer.count)
    let base = unsafe try address()
    lock.withLock { unsafe buffer.baseAddress!.copyMemory(from: base + Int(offset), byteCount: n) }
    return n
  }

  /// Where its bytes are mapped: a writable file's mapping, or the view.
  func address() throws(NodeError) -> UnsafeMutableRawPointer {
    if isWindow { throw .unsupported }
    if let m = unsafe mappedBase { return unsafe m }
    return unsafe try lock.withLock { () throws(NodeError) -> UnsafeMutableRawPointer in
      if let v = unsafe viewBase { return unsafe v }
      do throws(Status) {
        let m = try NodeMemory.map(vmo, length: Int(capacity), writable: false)
        let a = unsafe m.address
        view = consume m
        unsafe viewBase = unsafe a
        return unsafe a
      } catch {
        throw .io
      }
    }
  }

  /// Writes `buffer` at `offset`, as `write(offset:_:)` does, from the
  /// ring's data area with no array between: how much it wrote.
  func write(offset: UInt64, from buffer: UnsafeRawBufferPointer) throws(NodeError) -> UInt32 {
    guard writable else { throw .unsupported }
    guard offset < capacity, let base = unsafe mappedBase else { return 0 }
    let n = Swift.min(buffer.count, Int(capacity - offset))
    lock.withLock {
      if growable, offset > length { zeroLocked(length, offset) }
      unsafe (base + Int(offset)).copyMemory(from: buffer.baseAddress!, byteCount: n)
      if growable { length = Swift.max(length, offset + UInt64(n)) }
    }
    return UInt32(n)
  }

  /// Writes `data` at `offset`, as much as fits before its end (none at
  /// or past it, as a disk's partition): how much it wrote.
  func write(offset: UInt64, _ data: [UInt8]) throws(NodeError) -> UInt32 {
    guard writable else { throw .unsupported }
    guard offset < capacity else { return 0 }
    let n = Swift.min(data.count, Int(capacity - offset))
    let bytes = n == data.count ? data : Array(data[..<n])
    guard growable else {
      mapped?.write(bytes, at: Int(offset))
      return UInt32(n)
    }
    // Past the end: what lies between is zeros, never an older write's.
    lock.withLock {
      if offset > length { zeroLocked(length, offset) }
      mapped?.write(bytes, at: Int(offset))
      length = Swift.max(length, offset + UInt64(n))
    }
    return UInt32(n)
  }

  /// Another handle to it, to read and map, and to run if `executable`
  /// (only if the tree said it may, and its handle can).
  func share(executable: Bool) throws(NodeError) -> NodeIPC.Memory {
    guard !executable || self.executable || runs else { throw .denied }
    do throws(Status) {
#if hasFeature(Embedded) || VECTRAOS
      if isPart { return NodeIPC.Memory(vmo: try shareCopy(executable: executable), size: size) }
      if isWindow { return NodeIPC.Memory(vmo: try vmo.duplicate(Rights.mapRead | Rights.mapWrite | Rights.inspect | Rights.grant), size: size) }
#endif
      return NodeIPC.Memory(vmo: try NodeMemory.share(vmo, executable: executable), size: size)
    } catch {
      throw executable ? .denied : .io
    }
  }
}

/// A session watching a node; it goes once the session has closed.
final class Watcher: @unchecked Sendable {
  let session: SessionState
  init(_ session: SessionState) { self.session = session }
}

/// What a session shares with the tree: its dispatcher id, its queue, and
/// whether it has closed (no weak references in Embedded Swift, so
/// watchers ask).
final class SessionState: @unchecked Sendable {
  var id: UInt64 = 0
  var changes = ChangeQueue()
  var closed = false
  /// Its calls held for later (D84), and the reads and writes held (D94):
  /// on `stream`, the stream node the session is at.
  let deferral = IPCDeferral()
  var reads: [(header: MessageHeader, max: UInt32)] = []
  var writes: [(header: MessageHeader, data: [UInt8])] = []
  /// Forwarded batches answered (D135), to send on the dispatcher's
  /// thread: each reply's parts, its channel raw (0: none), and whether
  /// it answers `openAhead`. The tree's lock guards it.
  var forwarded: [Forwarded] = []
  var stream: TreeNode?
  /// Its own stream, at a stream whose channels each read their own.
  var channel: NodeStreamChannel?
  /// Its ring pair, if one is attached: reads it holds wait on the stream
  /// too (D93).
  var bulk: BulkServer?
}

/// A forwarded batch's reply, held for the dispatcher's thread.
struct Forwarded {
  var header: MessageHeader
  var results: [NodeIPC.Outcome]
  var failure: NodeIPC.Failure?
  var node: RawHandle
  var ahead: Bool
}

/// Held only by a session's server: when the dispatcher drops the server
/// (its channel closed), this marks the session closed.
final class SessionEnd: @unchecked Sendable {
  let tree: NodeTree
  let state: SessionState
  /// Its ring pair for bulk reads and writes, if one is attached (D67):
  /// the dispatcher's watch of its doorbell holds it.
  var bulk: BulkServer?
  init(_ tree: NodeTree, _ state: SessionState) {
    self.tree = tree
    self.state = state
  }
  deinit {
    let (last, unsent) = tree.locked { () -> (Bool, [RawHandle]) in
      state.closed = true
      tree.sessions -= 1
      defer { state.forwarded = [] }
      return (tree.sessions == 0, state.forwarded.map { $0.node })
    }
    for raw in unsent where raw != 0 { close(raw: raw) }
    if last { tree.lastClosed?() }
    if let bulk { tree.dispatcher.unwatch(bulk.watch) }
    state.bulk = nil
    if let node = state.stream {
      tree.locked { node.waiting.removeAll { $0 === state } }
      if let channel = state.channel { channel.closed() } else if case .stream(let s) = node.content { s.closed() }
    }
  }
}

/// Something more sessions may come by (an endpoint, a capability given
/// out): the tree has a client as long as one is held.
final class TreeHold: @unchecked Sendable {
  let tree: NodeTree
  init(_ tree: NodeTree) {
    self.tree = tree
    tree.locked { tree.sessions += 1 }
  }
  deinit {
    let last = tree.locked { () -> Bool in
      tree.sessions -= 1
      return tree.sessions == 0
    }
    if last { tree.lastClosed?() }
  }
}

public final class NodeTree: @unchecked Sendable {
  public let root: TreeNode
  let dispatcher: IPCDispatcher
  let mutex = Lock()
  var lastPath: UInt64 = 1
  var seq: UInt64 = 0
  static let logLength = 64
  /// What the clients of one directory a service lets them create in may make
  /// there: nodes (all under it), the depth of a node below it, and the length of a
  /// file. One more is refused (`denied`; a file's length, `invalid`).
  public static let maxClientNodes = 4096
  public static let maxClientDepth = 32
  public static let maxClientFile = 1 << 20

  /// Its channels open (sessions), and what runs when the last closes.
  var sessions = 0
  /// Called (on the dispatcher's thread) when the last channel served
  /// from this tree closes: an env group goes then (D81).
  public var lastClosed: (() -> Void)?

  /// `rootAllowsCreate`: clients may create in its root (an env group's).
  public init(dispatcher: IPCDispatcher, rootAllowsCreate: Bool = false) {
    self.dispatcher = dispatcher
    root = TreeNode(name: "", path: 1, content: .directory(allowsCreate: rootAllowsCreate))
  }

  /// Breaks the parent links, so the nodes go with the tree. A loop, and each
  /// node lets go of its children first: a chain clients (or a service) made
  /// as deep as they liked would otherwise take a frame a level to free.
  deinit {
    var stack = [root]
    while let n = stack.popLast() {
      n.parent = nil
      stack.append(contentsOf: n.children)
      n.children = []
    }
  }

  /// What the clients of `node` (a directory a service lets them create in) have
  /// made under it and may: its nodes now, and the most.
  public func clientNodes(under node: TreeNode) -> (nodes: Int, limit: Int) {
    (locked { node.quota?.nodes ?? 0 }, Self.maxClientNodes)
  }

  func locked<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
    mutex.lock()
    defer { mutex.unlock() }
    return try body()
  }

  // MARK: Building

  /// The directory at `path`, made (with any parents) if need be.
  @discardableResult
  /// `maxClientFile`: the most a file clients make under it may hold (a service
  /// that stages big files, by default `NodeTree.maxClientFile`).
  public func directory(_ path: String, allowsCreate: Bool = false, maxClientFile: Int = NodeTree.maxClientFile)
    -> TreeNode
  {
    let node = place(path, .directory(allowsCreate: allowsCreate))
    locked {
      if case .directory = node.content { node.content = .directory(allowsCreate: allowsCreate) }
      node.clientFile = maxClientFile
    }
    return node
  }

  /// The most `node`, a file clients made, may hold: its directory's (under the lock).
  func clientFileLimit(_ node: TreeNode) -> Int {
    var owner = node
    while owner.removable, let up = owner.parent { owner = up }
    return owner.clientFile
  }

  /// Runs `body` before each walk through, and each listing of, the
  /// directory at `path` ("" for the root), whose entries come and go:
  /// `body` adds and removes them. The strong capture is the tree's for
  /// good (no weak references in tier 0).
  public func refresh(_ path: String, _ body: @escaping @Sendable () -> Void) {
    let node = path.isEmpty ? root : directory(path)
    locked { node.refresh = body }
  }

  /// A file holding `bytes`.
  @discardableResult
  public func file(_ path: String, _ bytes: [UInt8], writable: Bool = false) -> TreeNode {
    place(path, .bytes(bytes, writable: writable))
  }

  /// A file whose contents are `vmo`'s first `size` bytes, read only, given
  /// as memory to read or map, and to run if `executable` (a boot image's
  /// programs).
  @discardableResult
  public func memory(_ path: String, _ vmo: consuming Handle, size: UInt64, executable: Bool) -> TreeNode {
    place(path, .memory(Backing(vmo, size: size, executable: executable)))
  }

#if hasFeature(Embedded) || VECTRAOS
  /// A device's pages, `window` over them, as memory its clients map to read
  /// and write (the boot framebuffer). It has no bytes to read or write here.
  @discardableResult
  public func memory(_ path: String, window: consuming Handle, size: UInt64) -> TreeNode {
    place(path, .memory(Backing(window: window, size: size)))
  }

  /// A read-only file of `size` bytes mapped at `base` for as long as the
  /// tree is served (a boot image's). Its memory is a copy, which can't run;
  /// with `runs`, a client that asks to run it is given one that can, sealed.
   public func memory(_ path: String, at base: UnsafeRawPointer, size: UInt64, runs: Bool = false) -> TreeNode {
    place(path, .memory(unsafe Backing(at: base, size: size, runs: runs)))
  }
#endif

  /// A file of `vmo`'s first `size` bytes that clients may write in place
  /// but not grow, nor run: a disk's (ramdisk(4)). Its memory is given
  /// read only.
  @discardableResult
  public func memory(_ path: String, writable vmo: consuming Handle, size: UInt64) throws(Status) -> TreeNode {
    place(path, .memory(try Backing(writable: vmo, size: size)))
  }

  /// A file of memory that clients write, as long as its highest write, up
  /// to `capacity` bytes of `vmo`, and cut by wstat: an image staged to
  /// hand on (/dev/warm, D101). Its memory is given read only.
  @discardableResult
  public func memory(_ path: String, growable vmo: consuming Handle, capacity: UInt64) throws(Status) -> TreeNode {
    place(path, .memory(try Backing(writable: vmo, size: capacity, growable: true)))
  }

  /// A memory file's length, if `node` is one.
  public func length(_ node: TreeNode) -> UInt64? {
    guard case .memory(let m) = locked({ node.content }) else { return nil }
    return m.size
  }

  /// A text leaf: `read` renders it on every read; `write`, if given, takes
  /// each write as one command (a `ctl` leaf).
  @discardableResult
  public func text(_ path: String, read: @escaping @Sendable () -> String,
                   write: (@Sendable (String) throws(NodeError) -> Void)? = nil) -> TreeNode {
    place(path, .text(read: read, write: write))
  }

  /// A file of `size()` bytes the service holds elsewhere (a disk): `read`
  /// gives up to so many from an offset (none at the end), and `write`, if
  /// given, takes all it is handed or throws.
  @discardableResult
  public func device(_ path: String, size: @escaping () -> UInt64,
                     read: @escaping (_ offset: UInt64, _ max: Int) throws(NodeError) -> [UInt8],
                     write: ((_ offset: UInt64, _ data: [UInt8]) throws(NodeError) -> Void)? = nil) -> TreeNode {
    place(path, .device(NodeDevice(size: size, read: read, write: write)))
  }

  /// A typed protocol at `path`: a batch that opens it makes a channel and
  /// hands one end to `connect` (on the dispatcher's thread) to serve, and
  /// the other to the client. Walks can't go through it.
  @discardableResult
  public func service(_ path: String, connect: @escaping (consuming Handle) throws(Status) -> Void) -> TreeNode {
    place(path, .service(connect: connect))
  }

  /// Another service's node at `path`: batches that walk into it go on
  /// there. Mounting again where one is gives it the new channel. If the
  /// other service goes, the node goes too, unless `removeWhenGone` is
  /// false: then batches into it fail with `io` until it is mounted again.
  @discardableResult
  public func mount(_ path: String, _ channel: consuming Handle, removeWhenGone: Bool = true) -> TreeNode {
    let remote = Remote(channel, removeWhenGone: removeWhenGone)
    if let existing = node(path) {
      let replaced = locked { () -> [Watcher]? in
        guard case .remote = existing.content, !existing.detached else { return nil }
        existing.content = .remote(remote)
        return modifiedLocked(existing)
      }
      if let replaced {
        wake(replaced)
        return existing
      }
    }
    return place(path, .remote(remote))
  }

  /// The node at `path`, if there is one.
  public func node(_ path: String) -> TreeNode? {
    locked {
      var at: TreeNode? = root
      for name in NodeIPC.names(path) { at = at?.child(name) }
      return at
    }
  }

  /// Replaces a file's bytes.
  public func setContents(_ node: TreeNode, _ bytes: [UInt8]) {
    let woken = locked {
      if case .bytes(_, let writable) = node.content { node.content = .bytes(bytes, writable: writable) }
      return modifiedLocked(node)
    }
    wake(woken)
  }

  /// Replaces a read-only memory file's VMO (a resolved theme, made again
  /// at each change): those who mapped the old one keep it, and watchers
  /// hear of the new one.
  public func setMemory(_ node: TreeNode, _ vmo: consuming Handle, size: UInt64, executable: Bool = false) {
    let backing = Backing(vmo, size: size, executable: executable)
    let woken = locked {
      if case .memory = node.content { node.content = .memory(backing) }
      return modifiedLocked(node)
    }
    wake(woken)
  }

  /// Sets a node's attributes.
  public func setAttributes(_ node: TreeNode, _ attributes: [NodeIPC.Attribute]) {
    wake(locked {
      node.attributes = attributes
      return modifiedLocked(node)
    })
  }

  /// Says a node changed (a text leaf whose rendering did): a new version,
  /// and watchers hear of it.
  public func touch(_ node: TreeNode) { wake(locked { modifiedLocked(node) }) }

  /// Removes a node and everything under it.
  public func remove(_ node: TreeNode) { wake(locked { removeLocked(node) }) }

  /// The node at `path`, made with `content` (and parent directories).
  func place(_ path: String, _ content: TreeNode.Content) -> TreeNode {
    let names = NodeIPC.names(path)
    precondition(!names.isEmpty && names.allSatisfy(NodeIPC.isValidName), "bad path")
    var woken: [Watcher] = []
    let node = locked { () -> TreeNode in
      var at = root
      for (i, name) in names.enumerated() {
        if let child = at.child(name) {
          at = child
          continue
        }
        let last = i == names.count - 1
        let (child, w) = addLocked(name, to: at, last ? content : .directory(allowsCreate: false))
        woken += w
        at = child
      }
      return at
    }
    wake(woken)
    return node
  }

  // MARK: Changes (under the lock)

  func addLocked(_ name: String, to parent: TreeNode, _ content: TreeNode.Content) -> (TreeNode, [Watcher]) {
    lastPath += 1
    let child = TreeNode(name: name, path: lastPath, content: content)
    child.parent = parent
    parent.children.append(child)
    parent.version &+= 1
    parent.modified = realtime()
    return (child, notifyLocked(parent, .created, name))
  }

  func modifiedLocked(_ node: TreeNode) -> [Watcher] {
    node.version &+= 1
    node.modified = realtime()
    var woken = notifyLocked(node, .modified, node.name)
    if let parent = node.parent { woken += notifyLocked(parent, .modified, node.name) }
    return woken
  }

  func removeLocked(_ node: TreeNode) -> [Watcher] {
    guard let parent = node.parent, !node.detached else { return [] }
    parent.children.removeAll { $0 === node }
    parent.version &+= 1
    var woken = notifyLocked(node, .removed, node.name) + notifyLocked(parent, .removed, node.name)
    for child in node.children { woken += notifyLocked(child, .removed, child.name) }
    // What clients made is counted against the directory a service made.
    var owner: TreeNode? = node.removable ? parent : nil
    while let o = owner, o.removable { owner = o.parent }
    var made = 0
    // No cycle keeps a removed subtree alive, and none of it is walked by recursion.
    var stack = [node]
    while let n = stack.popLast() {
      n.detached = true
      n.parent = nil
      if n.removable { made += 1 }
      stack.append(contentsOf: n.children)
      n.children = []
    }
    if let q = owner?.quota { q.nodes = Swift.max(0, q.nodes - made) }
    return woken
  }

  /// Logs a change to `node` and queues it for its watchers: those to wake.
  func notifyLocked(_ node: TreeNode, _ kind: NodeIPC.ChangeKind, _ name: String) -> [Watcher] {
    seq += 1
    let change = NodeIPC.Change(seq: seq, node: node.path, kind: kind, name: name)
    node.log.append(change)
    if node.log.count > Self.logLength { node.lostThrough = node.log.removeFirst().seq }
    node.watchers.removeAll { $0.session.closed }
    for w in node.watchers { w.session.changes.append(change) }
    return node.watchers
  }

  /// Asks the dispatcher to send what the watchers have queued.
  func wake(_ watchers: [Watcher]) {
    for w in watchers where !w.session.closed { dispatcher.wake(w.session.id) }
  }

  // MARK: Serving

  /// Serves Node on `channel`, at the root.
  public func serve(_ channel: consuming Handle) throws(Status) { try serve(channel, at: root) }

#if hasFeature(Embedded) || VECTRAOS
  /// Serves Node on `channel` (a service's endpoint, or a pair's serving
  /// end), at `node`: each session attached to it has a server of its own.
  public func serve(_ channel: consuming Handle, at node: TreeNode) throws(Status) {
    let hold = TreeHold(self)
    try dispatcher.listen(channel) { [self] in
      withExtendedLifetime(hold) { served(at: node) }
    }
  }

  /// A capability for `node`, served at it. Its first session has a server
  /// from now (a stream's bytes are kept for it from here on).
  func capability(_ node: TreeNode) throws(Status) -> Handle {
    let hold = TreeHold(self)
    return try dispatcher.connect(served(at: node)) { [self] in withExtendedLifetime(hold) { served(at: node) } }
  }

  /// A session's server, for the dispatcher to give a session.
  func served(at node: TreeNode) -> IPCServed {
    let state = SessionState()
    let served = dispatcher.serving(server(at: node, state)) { [self] (s: inout NodeIPC.NodeServer<Session>) throws(IPCError<Never>) in
      try answer(state, &s)
    }
    state.id = served.id
    return served
  }
#else
  /// Serves Node on `channel`, at `node`.
  public func serve(_ channel: consuming Handle, at node: TreeNode) throws(Status) {
    let state = SessionState()
    state.id = try dispatcher.add(server(at: node, state, channel: channel)) { [self] (s: inout NodeIPC.NodeServer<Session>) throws(IPCError<Never>) in
      try answer(state, &s)
    }
  }

  /// A channel to `node`, served at it.
  func capability(_ node: TreeNode) throws(Status) -> Handle {
    let ends = try Channel.create()
    try serve(ends.b, at: node)
    return ends.a
  }
#endif

  /// A session's server at `node`; its `state` is told its stream is open.
  func server(at node: TreeNode, _ state: SessionState, channel: consuming Handle? = nil) -> NodeIPC.NodeServer<Session> {
    locked { sessions += 1 }
    let impl = Session(tree: self, node: node, state: state, end: SessionEnd(self, state))
#if hasFeature(Embedded) || VECTRAOS
    var server = NodeIPC.NodeServer(impl: impl)
#else
    var server = NodeIPC.NodeServer(channel: channel!, impl: impl)
#endif
    server.connection.deferral = state.deferral
    if case .stream(let s) = node.content {
      state.stream = node
      if let open = s.perChannel { state.channel = open() } else { s.opened() }
    }
    return server
  }

  /// A session's wake: the answers that have come for its held calls, then
  /// its changes.
  func answer(_ state: SessionState, _ s: inout NodeIPC.NodeServer<Session>) throws(IPCError<Never>) {
    let answered = locked { () -> [Forwarded] in
      defer { state.forwarded = [] }
      return state.forwarded
    }
    // A failed send ends the channel: the channels in the replies after
    // it are closed, not sent.
    var unsent: IPCError<Never>?
    for f in answered {
      guard unsent == nil else {
        if f.node != 0 { close(raw: f.node) }
        continue
      }
      let reply = NodeIPC.Reply(results: f.results, failure: f.failure, node: f.node == 0 ? nil : Handle(raw: f.node))
      do throws(IPCError<Never>) {
        if f.ahead {
          try s.connection.send(try NodeIPC._reply_Node_openAhead(NodeIPC.Ahead(reply), to: f.header))
        } else {
          try s.connection.send(try NodeIPC._reply_Node_batch(reply, to: f.header))
        }
      } catch {
        unsent = error
      }
    }
    if let unsent { throw unsent }
    try answerHeld(state, &s)
    state.bulk?.answerHeld()
    settle(state)
    // Its changes, as many as its reader has room for (Changes.swift).
    if locked({ !state.changes.isEmpty }) {
      let unread = s.connection.unread
      for c in locked({ state.changes.take(unread: unread) }) { try s.sendChanged(c) }
    }
  }
}

/// Nanoseconds since the Unix epoch (Sys's clock).
func realtime() -> Int64 { Clock.realtime() }

/// One channel's view of the tree: the node it is at, where each batch
/// starts.
struct Session: NodeIPC.NodeHandler {
  let tree: NodeTree
  let node: TreeNode
  let state: SessionState
  /// Marks the session closed when the server holding this goes.
  let end: SessionEnd

  mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply { run(ops, open: open, ahead: false) }

  /// A tree's nodes give no bytes ahead: their reads may wait or change
  /// what they read (streams, generated files).
  mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    NodeIPC.Ahead(run(ops, open: true, ahead: true))
  }

  /// No fids: a tree's clients open channels (and a mount's service may
  /// keep none).
  func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    throw .unsupported
  }

  func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    throw .unsupported
  }

  func clunk(_ fids: [UInt32]) throws(NodeError) { throw .unsupported }

  /// This session's node, served on the caller's channel; dropped
  /// (closed) if it can't be.
  func clone(_ channel: consuming Handle) { _ = try? tree.serve(channel, at: node) }

  /// A batch, for `batch` or (`ahead`) `openAhead`, whose reply a
  /// forwarded one must be sent as; under `openAhead` a stream's read or
  /// write doesn't wait (its held reply would be `batch`'s).
  mutating func run(_ ops: [NodeIPC.Op], open: Bool, ahead: Bool) -> NodeIPC.Reply {
    var results: [NodeIPC.Outcome] = []
    guard ops.count <= NodeIPC.maxOps else { return failed(results, 0, .tooManyOps) }
    // This session's own node is another service's (a mount opened with no
    // name past it): so is the batch, whether or not it walks.
    if case .remote(let remote) = tree.locked({ node.detached ? nil : node.content }) {
      return forward(ops, open: open, ahead: ahead, to: remote, at: node, after: results, qids: [], index: 0)
    }
    var at = node
    for i in ops.indices {
      do throws(NodeError) {
        switch ops[i] {
        case .walk(let names):
          let (qids, end, rest) = try walk(names, from: at)
          if case .remote(let remote) = end.content {
            // The rest of the walk, and of the batch, is the other service's.
            return forward([.walk(names: rest)] + ops[(i + 1)...], open: open, ahead: ahead, to: remote, at: end,
                           after: results, qids: qids, index: i)
          }
          results.append(.walked(qids))
          at = end
        case .stat(let fields):
          results.append(.stat(try tree.locked { () throws(NodeError) in stat(try live(at), fields) }))
        case .readdir(let cursor, let max, let fields):
          results.append(.dir(try readdir(at, cursor: cursor, max: max, fields: fields)))
        case .read(let offset, let max):
          if i == 0, !ahead, at === node, case .stream(let s) = at.content {
            // A read that waits (D84): held, the reply sent later.
            guard let bytes = try tree.readOrHold(at, s, max: max, state) else {
              return NodeIPC.Reply(results: [], failure: nil, node: nil)
            }
            results.append(.data(bytes))
          } else {
            results.append(.data(try tree.read(at, offset: offset, max: max)))
          }
        case .write(let offset, let data):
          if i == 0, !ahead, at === node, case .stream(let s) = at.content {
            // A write that waits (D94): held, the reply sent later.
            guard let n = try tree.writeOrHold(at, s, data, state) else {
              return NodeIPC.Reply(results: [], failure: nil, node: nil)
            }
            results.append(.wrote(n))
          } else if at === node, let write = state.channel?.write {
            results.append(.wrote(try write(data) ?? 0))  // not waiting: mid-batch
          } else {
            results.append(.wrote(try tree.write(at, offset: offset, data)))
          }
        case .watch(let since):
          results.append(.watching(try watch(at, since: since)))
        case .create(let name, let kind):
          at = try create(at, name, kind: kind)
          results.append(.created(at.qid))
        case .remove:
          try remove(at)
          results.append(.removed)
        }
      } catch {
        return failed(results, i, error)
      }
    }
    guard open else { return NodeIPC.Reply(results: results, failure: nil, node: nil) }
    do throws(NodeError) {
      return NodeIPC.Reply(results: results, failure: nil, node: try opened(at))
    } catch {
      return failed(results, ops.count, error)  // the open itself
    }
  }

  /// The reply to a batch whose operation `index` failed.
  func failed(_ results: [NodeIPC.Outcome], _ index: Int, _ error: NodeError) -> NodeIPC.Reply {
    NodeIPC.Reply(results: results, failure: NodeIPC.Failure(index: UInt32(index), code: error.rawValue), node: nil)
  }

  /// The node, if it is still in the tree.
  func live(_ node: TreeNode) throws(NodeError) -> TreeNode {
    guard !node.detached else { throw .notFound }
    return node
  }

  /// Walks `names` from `start`: the qids, the node reached, and the names
  /// left when it is another service's node.
  func walk(_ names: [String], from start: TreeNode) throws(NodeError) -> ([NodeIPC.Qid], TreeNode, [String]) {
    guard names.count <= NodeIPC.maxWalk else { throw .tooManyNames }
    guard names.allSatisfy(NodeIPC.isValidName) else { throw .badName }
    // The directories it passes through that refresh, brought up to date
    // first (each before what it holds is looked at).
    var hooks: [@Sendable () -> Void] = []
    var known: [TreeNode] = []
    repeat {
      hooks = []
      tree.locked {
        var at: TreeNode? = start
        for name in [""] + names {
          guard let node = at, !node.detached else { break }
          if !name.isEmpty { at = node.child(name) }
          if !name.isEmpty, at == nil { break }
          if let n = name.isEmpty ? node : at, let r = n.refresh, !known.contains(where: { $0 === n }) {
            known.append(n)
            hooks.append(r)
            break  // what's past it may change
          }
        }
      }
      for h in hooks { h() }
    } while !hooks.isEmpty
    return try tree.locked { () throws(NodeError) -> ([NodeIPC.Qid], TreeNode, [String]) in
      var at = try live(start)
      var qids: [NodeIPC.Qid] = []
      for (i, name) in names.enumerated() {
        if case .remote = at.content { return (qids, at, Array(names[i...])) }
        guard at.kind == .directory else { throw .notDirectory }
        guard let next = at.child(name) else { throw .notFound }
        at = next
        qids.append(at.qid)
      }
      return (qids, at, [])
    }
  }

  /// Hands the rest of a batch to another service, whose node `end` is,
  /// on that service's forwarding thread (D135): the call is held, and the
  /// dispatcher goes on serving the tree; the reply, joined to this one's,
  /// is sent from the session's wake.
  func forward(_ ops: [NodeIPC.Op], open: Bool, ahead: Bool, to remote: Remote, at end: TreeNode,
               after results: [NodeIPC.Outcome], qids: [NodeIPC.Qid], index: Int) -> NodeIPC.Reply
  {
    guard let header = state.deferral.hold() else {  // outside a call: here
      return Self.forwarded(ops, open: open, to: remote, at: end, after: results, qids: qids, index: index, tree: tree)
    }
    let (tree, state) = (tree, state)
    remote.forward {
      let reply = Self.forwarded(ops, open: open, to: remote, at: end, after: results, qids: qids, index: index,
                                 tree: tree)
      let (outcomes, failure) = (reply.results, reply.failure)
      let node = reply.node
      let raw = node?.release() ?? 0
      let kept = tree.locked { () -> Bool in
        guard !state.closed else { return false }
        state.forwarded.append(Forwarded(header: header, results: outcomes, failure: failure, node: raw, ahead: ahead))
        return true
      }
      if kept { tree.dispatcher.wake(state.id) } else if raw != 0 { close(raw: raw) }
    }
    return NodeIPC.Reply(results: [], failure: nil, node: nil)
  }

  /// Runs the rest of a batch at another service's node and joins its
  /// reply to this one's: its first result (the walk's rest) to the walk's
  /// qids, its failure counted from `index`.
  static func forwarded(_ ops: [NodeIPC.Op], open: Bool, to remote: Remote, at end: TreeNode,
                        after results: [NodeIPC.Outcome], qids: [NodeIPC.Qid], index: Int, tree: NodeTree)
    -> NodeIPC.Reply
  {
    func failed(_ error: NodeError) -> NodeIPC.Reply {
      NodeIPC.Reply(results: results, failure: NodeIPC.Failure(index: UInt32(index), code: error.rawValue), node: nil)
    }
    let reply: NodeIPC.Reply
    do throws(IPCError<Never>) {
      reply = try remote.batch(ops, open: open)
    } catch {
      // The other service is gone: so is its node, or it waits for another.
      guard remote.removeWhenGone else { return failed(.io) }
      tree.remove(end)
      return failed(.notFound)
    }
    // The other service's reply is its own to get wrong: no more results than the
    // operations sent, and a failure at one of them (or, past them, at the open).
    guard reply.results.count <= ops.count, reply.failure.map({ Int($0.index) <= ops.count }) ?? true else {
      return failed(.io)
    }
    var joined = results
    var theirs = reply.results[...]
    if case .walked(let more)? = theirs.first {
      joined.append(.walked(qids + more))
      theirs = theirs.dropFirst()
    }
    joined += theirs
    let failure = reply.failure.map { NodeIPC.Failure(index: $0.index + UInt32(index), code: $0.code) }  // both small: checked above
    let node = reply.node
    return NodeIPC.Reply(results: joined, failure: failure, node: node)
  }

  /// A channel to `node` for the client: Node served at it, or for a
  /// service node, its own protocol.
  func opened(_ node: TreeNode) throws(NodeError) -> Handle {
    let content = try tree.locked { () throws(NodeError) in try live(node).content }
    do throws(Status) {
      if case .service(let connect) = content {
        let ends = try tree.dispatcher.pair()
        try connect(ends.b)
        return ends.a
      }
      return try tree.capability(node)
    } catch {
      throw .io
    }
  }

  func stat(_ node: TreeNode, _ fields: UInt32) -> NodeIPC.Stat {
    var size: UInt64 = 0
    if fields & NodeIPC.Fields.size != 0 {
      if case .bytes(let b, _) = node.content { size = UInt64(b.count) }
      if case .memory(let m) = node.content { size = m.size }
      if case .device(let d) = node.content { size = d.size() }
    }
    return NodeIPC.Stat(
      qid: node.qid, name: node.name, size: size,
      modified: fields & NodeIPC.Fields.modified != 0 ? node.modified : 0,
      attributes: fields & NodeIPC.Fields.attributes != 0 ? node.attributes : [])
  }

  func readdir(_ node: TreeNode, cursor: UInt64, max: UInt32, fields: UInt32) throws(NodeError) -> NodeIPC.DirBatch {
    // A listing's first page sees the directory brought up to date.
    if cursor == 0, let refresh = tree.locked({ node.refresh }) { refresh() }
    return try tree.locked { () throws(NodeError) in
      let at = try live(node)
      guard at.kind == .directory else { throw .notDirectory }
      var entries: [NodeIPC.Stat] = []
      // The cursor is the path of the last entry given (0: the start): children
      // are in the order they were made, which is the order of their paths, so
      // an entry removed from before it moves nothing.
      var i = cursor == 0 ? 0 : at.children.firstIndex { $0.path > cursor } ?? at.children.count
      var bytes = 0
      // A page stays well inside one message.
      while i < at.children.count, entries.count < Int(Swift.max(1, Swift.min(max, 256))), bytes < 32_768 {
        let s = stat(at.children[i], fields)
        bytes += 64 + s.name.utf8.count + s.attributes.reduce(0) { $0 + 48 + $1.name.utf8.count + $1.value.count }
        entries.append(s)
        i += 1
      }
      return NodeIPC.DirBatch(entries: entries, next: i > 0 && !entries.isEmpty ? at.children[i - 1].path : cursor,
                              done: i >= at.children.count)
    }
  }

  /// Attaches a ring pair for bulk reads and writes of this session's
  /// node (D67), each up to the data area's size, by the same code as a
  /// batch's.
  mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) {
    // A stream whose channels take ring pairs of their own (a video
    // session's ports): the channel decides what an attach means.
    if let hook = state.channel?.attach {
      try hook(bulk, tree.dispatcher)
      return
    }
    guard end.bulk == nil else { throw .exists }
    let tree = self.tree, at = node, state = self.state
    let io: BulkServer.IO = { op, offset, buffer throws(NodeError) in
      // A memory file's bytes go straight between its VMO and the ring's
      // data area (D103); anything else through the batch's code.
      if case .memory(let m) = try tree.locked({ () throws(NodeError) in try tree.live(at).content }) {
        if op == NodeBulk.read { return UInt32(unsafe try m.read(offset: offset, into: buffer)) }
        let n = unsafe try m.write(offset: offset, from: UnsafeRawBufferPointer(buffer))
        tree.wake(tree.locked { tree.modifiedLocked(at) })
        return n
      }
      if op == NodeBulk.read {
        guard let bytes = try tree.ringRead(at, state, offset: offset, max: buffer.count) else { return nil }
        unsafe bytes.withUnsafeBytes { unsafe buffer.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return UInt32(bytes.count)
      }
      return try tree.ringWrite(at, state, offset: offset, unsafe Array(UnsafeRawBufferPointer(buffer)), limit: buffer.count)
    }
    guard let server = unsafe BulkServer(bulk, io: io) else { throw .invalid }
    do throws(Status) {
      server.watch = try server.serverBell.watch(tree.dispatcher) {
        let live = server.serve()
        tree.settle(state)
        return live
      }
    } catch {
      throw .io
    }
    end.bulk = server
    state.bulk = server
    _ = server.serve()  // what came before the attach
    tree.settle(state)
  }

  /// This session's node's contents as memory: a memory file's VMO as it
  /// is (to run only if the tree said it may), any other file's copied
  /// into a new VMO, which can't run.
  func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory {
    let content = try tree.locked { () throws(NodeError) in try live(node).content }
    let bytes: [UInt8]
    switch content {
    case .memory(let m): return try m.share(executable: executable)
    case .directory, .remote: throw .isDirectory
    case .service, .stream, .device: throw .unsupported
    case .bytes(let b, _): bytes = b
    case .text(let render, _): bytes = Array(render().utf8)
    }
    guard !executable else { throw .denied }
    do throws(Status) {
      let vmo = try NodeMemory.create(size: Swift.max(bytes.count, 1))
      if !bytes.isEmpty {
        let m = try NodeMemory.map(vmo, length: bytes.count)
        m.write(bytes, at: 0)
      }
      return NodeIPC.Memory(vmo: try NodeMemory.share(vmo, executable: false), size: UInt64(bytes.count))
    } catch {
      throw .io
    }
  }

  func watch(_ node: TreeNode, since seq: UInt64) throws(NodeError) -> UInt64 {
    let state = self.state
    let (now, replay) = try tree.locked { () throws(NodeError) -> (UInt64, Bool) in
      let at = try live(node)
      if !at.watchers.contains(where: { $0.session === state }) { at.watchers.append(Watcher(state)) }
      guard seq > 0 else { return (tree.seq, false) }
      if at.lostThrough > seq {
        state.changes.append(NodeIPC.Change(seq: tree.seq, node: at.path, kind: .overflow, name: at.name))
      }
      for c in at.log where c.seq > seq { state.changes.append(c) }
      return (tree.seq, !state.changes.isEmpty)
    }
    // Sent once this reply has gone.
    if replay { tree.dispatcher.wake(state.id) }
    return now
  }

  func create(_ node: TreeNode, _ name: String, kind: NodeIPC.NodeKind) throws(NodeError) -> TreeNode {
    guard NodeIPC.isValidName(name) else { throw .badName }
    guard kind != .service else { throw .unsupported }
    let (child, woken) = try tree.locked { () throws(NodeError) -> (TreeNode, [Watcher]) in
      let at = try live(node)
      guard case .directory(let allowsCreate) = at.content else { throw .notDirectory }
      guard allowsCreate else { throw .unsupported }
      guard at.child(name) == nil else { throw .exists }
      // What clients make under a directory a service made is bounded: its nodes, and
      // how deep they go.
      var owner = at, depth = 1
      while owner.removable, let up = owner.parent {
        owner = up
        depth += 1
      }
      guard depth <= NodeTree.maxClientDepth else { throw .denied }
      let quota = owner.quota ?? ClientQuota()
      owner.quota = quota
      guard quota.nodes < NodeTree.maxClientNodes else { throw .denied }
      quota.nodes += 1
      let content: TreeNode.Content = kind == .directory ? .directory(allowsCreate: true) : .bytes([], writable: true)
      let (child, woken) = tree.addLocked(name, to: at, content)
      child.removable = true
      return (child, woken)
    }
    tree.wake(woken)
    return child
  }

  func remove(_ node: TreeNode) throws(NodeError) {
    let woken = try tree.locked { () throws(NodeError) -> [Watcher] in
      let at = try live(node)
      guard at.removable else { throw .denied }
      guard at.children.isEmpty else { throw .notEmpty }
      return tree.removeLocked(at)
    }
    tree.wake(woken)
  }

  /// This session's node changed, as Plan 9's wstat: checked whole, then
  /// done whole. A client's node may be renamed and given a time; a
  /// writable file, a size.
  func wstat(_ change: NodeIPC.Wstat) throws(NodeError) {
    if let name = change.name, !NodeIPC.isValidName(name) { throw .badName }
    let woken = try tree.locked { () throws(NodeError) -> [Watcher] in
      let at = try live(node)
      if change.name != nil || change.modified != nil { guard at.removable, let _ = at.parent else { throw .denied } }
      if let size = change.size {
        if case .memory(let m) = at.content {
          // A growable memory file's length.
          guard m.growable else { throw .unsupported }
          guard size <= m.capacity else { throw .invalid }
        } else {
          guard case .bytes(_, let writable) = at.content else { throw at.kind == .directory ? .isDirectory : .unsupported }
          guard writable else { throw .unsupported }
          guard size <= (at.removable ? UInt64(tree.clientFileLimit(at)) : UInt64(Int32.max)) else { throw .invalid }
        }
      }
      if let name = change.name, !NodeIPC.same(name, at.name), at.parent?.child(name) != nil { throw .exists }
      var woken: [Watcher] = []
      if let size = change.size, case .memory(let m) = at.content { try m.resize(size) }
      if let size = change.size, case .bytes(var bytes, let writable) = at.content {
        if bytes.count > Int(size) { bytes.removeSubrange(Int(size)...) } else { bytes += [UInt8](repeating: 0, count: Int(size) - bytes.count) }
        at.content = .bytes(bytes, writable: writable)
      }
      if let name = change.name, !NodeIPC.same(name, at.name), let parent = at.parent {
        // Its directory hears one name go and another come.
        woken += tree.notifyLocked(parent, .removed, at.name)
        at.name = name
        parent.version &+= 1
        parent.modified = realtime()
        woken += tree.notifyLocked(parent, .created, name)
      }
      woken += tree.modifiedLocked(at)
      if let modified = change.modified { at.modified = modified }
      return woken
    }
    tree.wake(woken)
  }
}

// Reads and writes of a node's contents: a batch's, and a ring pair's (D67),
// which holds the tree, not a session.
extension NodeTree {
  func read(_ node: TreeNode, offset: UInt64, max: UInt32, limit: Int = NodeIPC.maxIO) throws(NodeError) -> [UInt8] {
    let content = try locked { () throws(NodeError) in try live(node).content }
    let bytes: [UInt8]
    switch content {
    case .directory, .remote: throw .isDirectory
    case .service: throw .unsupported
    case .bytes(let b, _): bytes = b
    case .text(let render, _): bytes = Array(render().utf8)  // outside the lock: it's the service's code
    case .memory(let m): return try m.read(offset: offset, max: Swift.min(Int(max), limit))
    case .device(let d): return try d.read(offset, Swift.min(Int(max), limit))
    case .stream(let s):  // not waiting: mid-batch, or a ring's; a channel's own stream has no channel here
      return s.perChannel == nil ? s.take(Swift.min(Int(max), limit)) ?? [] : []
    }
    guard offset < UInt64(bytes.count) else { return [] }
    let start = Int(offset)
    return Array(bytes[start..<Swift.min(bytes.count, start + Swift.min(Int(max), limit))])
  }

  func write(_ node: TreeNode, offset: UInt64, _ data: [UInt8], limit: Int = NodeIPC.maxIO) throws(NodeError)
    -> UInt32
  {
    guard data.count <= limit else { throw .invalid }
    let content = try locked { () throws(NodeError) in try live(node).content }
    switch content {
    case .directory, .remote:
      throw .isDirectory
    case .service:
      throw .unsupported
    case .memory(let m):
      let n = try m.write(offset: offset, data)
      wake(locked { modifiedLocked(node) })
      return n
    case .device(let d):
      guard let write = d.write else { throw .unsupported }
      try write(offset, data)
      wake(locked { modifiedLocked(node) })
    case .stream(let s):
      guard let write = s.write else { throw .unsupported }
      return try write(data) ?? 0  // not waiting: mid-batch
    case .text(_, let write):
      guard let write else { throw .unsupported }
      guard let command = String(validating: data, as: UTF8.self) else { throw .invalid }
      try write(command)
    case .bytes:
      let woken = try locked { () throws(NodeError) -> [Watcher] in
        guard case .bytes(var bytes, let writable) = node.content, !node.detached else { throw .notFound }
        guard writable else { throw .unsupported }
        guard offset <= UInt64(bytes.count) + UInt64(limit) else { throw .invalid }
        let start = Int(offset)
        guard !node.removable || start + data.count <= clientFileLimit(node) else { throw .invalid }
        if bytes.count < start + data.count { bytes += [UInt8](repeating: 0, count: start + data.count - bytes.count) }
        bytes.replaceSubrange(start..<(start + data.count), with: data)
        node.content = .bytes(bytes, writable: writable)
        return modifiedLocked(node)
      }
      wake(woken)
    }
    return UInt32(data.count)
  }

  /// The node, if it is still in the tree (under the lock).
  func live(_ node: TreeNode) throws(NodeError) -> TreeNode {
    guard !node.detached else { throw .notFound }
    return node
  }
}
