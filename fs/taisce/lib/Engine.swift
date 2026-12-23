// SPDX-License-Identifier: BSD-3-Clause

import TDCrypto

/// A change to apply to a value without reading it first: gefs's blind
/// deltas (filesystem.md §4), such as "set mtime and size" or "bump the
/// version".
public enum Delta: Equatable, Sendable {
  /// Overwrites bytes at `offset`.
  case put(offset: Int, bytes: [UInt8])
  /// Adds to the little-endian u64 at `offset`, wrapping.
  case add(offset: Int, value: UInt64)
}

/// One step of a transaction.
public enum Message: Equatable, Sendable {
  case insert(tree: UInt64, key: [UInt8], value: [UInt8])
  case delete(tree: UInt64, key: [UInt8])
  case delta(tree: UInt64, key: [UInt8], Delta)

  var tree: UInt64 {
    switch self {
    case .insert(let t, _, _), .delete(let t, _), .delta(let t, _, _): t
    }
  }
  var key: [UInt8] {
    switch self {
    case .insert(_, let k, _), .delete(_, let k), .delta(_, let k, _): k
    }
  }
}

/// Taisce's storage engine: trees by ID, changed by atomic batches of
/// messages, made durable a transaction group at a time through the log.
/// Callers never see nodes or blocks, so S1 can replace the commit layer
/// beneath this API (filesystem.md §2, §4).
public struct Engine<Device: BlockDevice>: ~Copyable {
  public var store: Store<Device>
  /// Every tree's root, by ID, sorted; `changed` marks those to record in
  /// the catalog at the next commit.
  var trees: [(id: UInt64, tree: BTree, changed: Bool)] = []
  var catalog: BTree
  /// The transaction group being built: one past the last committed.
  public private(set) var txg: UInt64
  /// File data was written since the last commit: the commit's barrier
  /// covers it.
  public var dataWritten = false {
    didSet { if dataWritten { dataUnflushed = true } }
  }
  /// Some of it may not be durable yet: no flush since.
  var dataUnflushed = false
  /// The operations since the last commit or fsync, for the intent log; and
  /// file blocks allocated for the batch about to be applied.
  var pendingOps: [IntentOp] = []
  var staged: [Extent] = []
  /// Where the next intent record goes (blocks into the region), and its seq.
  var intentAt: UInt64 = 0
  var intentSeq: UInt64 = 0
  public var nextInode: UInt64
  /// A commit failed on the device: what it had written (bitmap blocks
  /// marked written, trees marked unchanged, nodes still fresh) can't be
  /// trusted, so the engine writes nothing more until it's mounted again.
  public private(set) var stopped = false

  /// Stops writes until the next mount: something reached the device, or
  /// failed to, that later commits can't be trusted with.
  mutating func stop() { stopped = true }
  /// Lock-free readers (S1f), once enabled: their epochs, and what waits
  /// for them in limbo (snapshots replaced, blocks retired), oldest first,
  /// with the epoch each was retired in.
  public private(set) var readers: EpochManager?
  var limbo: [(epoch: UInt64, snapshot: Snapshot?, blocks: [Extent])] = []
  /// More than this many in limbo and the writer waits for readers.
  static var limboLimit: Int { 1024 }

  /// A new volume on `device`.
  public static func format(_ device: consuming Device, label: [UInt8], uuid: [UInt8], now: UInt64,
                            keybag: Keybag? = nil, cacheBytes: Int = Store<Device>.defaultCacheBytes)
    throws(TaisceError) -> Engine
  {
    let volume = try Volume.format(device, label: label, uuid: uuid, now: now, keybag: keybag)
    return try mount(volume.device, cacheBytes: cacheBytes)
  }

  /// Mounts the volume on `device`: its newest valid superblock, then the
  /// intent log's records for it replayed and committed. Its nodes are
  /// cached up to `cacheBytes`.
  public static func mount(_ device: consuming Device, cacheBytes: Int = Store<Device>.defaultCacheBytes)
    throws(TaisceError) -> Engine
  {
    var e = try Engine(Store(try Volume.open(device), cacheBytes: cacheBytes))
    try e.replayIntentLog()
    return e
  }

  init(_ store: consuming Store<Device>) throws(TaisceError) {
    self.store = store
    let sb = self.store.volume.superblock
    catalog = BTree(root: sb.catalogRoot)
    nextInode = sb.nextInode
    txg = sb.txg + 1
    for (key, value) in try catalog.scan(from: [], &self.store) {
      guard key.count == 8, value.count == NodePointer.size else { throw .corrupt(.catalog) }
      trees.append((Self.bigEndianID(key), BTree(root: NodePointer.get(value, at: 0)), false))
    }
    self.store.newestSnapshot = try snapshots().last?.txg ?? 0
  }

  static func idKey(_ id: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: id >> (56 - 8 * $0)) } }
  static func bigEndianID(_ key: [UInt8]) -> UInt64 { key.reduce(0) { $0 << 8 | UInt64($1) } }

  func treeIndex(_ id: UInt64) -> (found: Bool, at: Int) {
    var lo = 0, hi = trees.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if trees[mid].id < id { lo = mid + 1 } else { hi = mid }
    }
    return (lo < trees.count && trees[lo].id == id, lo)
  }

  /// Tree `id`'s root, or nil if it has never had entries.
  public func root(_ id: UInt64) -> BTree? {
    let t = treeIndex(id)
    return t.found ? trees[t.at].tree : nil
  }

  /// The IDs of every tree with entries.
  public var treeIDs: [UInt64] { trees.filter { !$0.tree.isEmpty }.map { $0.id } }

  // MARK: Reading

  public mutating func get(_ tree: UInt64, _ key: [UInt8]) throws(TaisceError) -> [UInt8]? {
    let t = treeIndex(tree)
    guard t.found else { return nil }
    return try trees[t.at].tree.get(key, &store)
  }

  /// The last entry of `tree` whose key is at most `key`.
  public mutating func floor(_ tree: UInt64, _ key: [UInt8]) throws(TaisceError) -> (key: [UInt8], value: [UInt8])? {
    let t = treeIndex(tree)
    guard t.found else { return nil }
    return try trees[t.at].tree.floor(key, &store)
  }

  public mutating func scan(_ tree: UInt64, from: [UInt8], to: [UInt8]? = nil, limit: Int = Int.max)
    throws(TaisceError) -> [(key: [UInt8], value: [UInt8])]
  {
    let t = treeIndex(tree)
    guard t.found else { return [] }
    return try trees[t.at].tree.scan(from: from, to: to, limit: limit, &store)
  }

  // MARK: Transactions

  /// Applies `batch` atomically: all of it, or (if one message fails)
  /// none. The messages are sorted by tree and key, keeping their order
  /// within a key. Durable after the next `commitGroup`.
  public mutating func apply(_ batch: [Message]) throws(TaisceError) {
    do {
      try applyOnce(batch)
    } catch .noSpace where hasLimboBlocks {
      // Back-pressure: space readers still hold comes back when they leave.
      waitForReaders()
      try applyOnce(batch)
    }
  }

  mutating func applyOnce(_ batch: [Message]) throws(TaisceError) {
    guard !stopped else { throw .readOnly }
    let ordered = batch.indices.sorted { a, b in
      let x = batch[a], y = batch[b]
      if x.tree != y.tree { return x.tree < y.tree }
      if x.key != y.key { return x.key.precedes(y.key) }
      return a < b
    }.map { batch[$0] }
    // To roll back to if a message fails: the roots and changed nodes as
    // they are (shared, copy-on-write), and the allocator's words as the
    // batch changes them. Re-applying old values instead could itself
    // need space, and fail, half-way.
    let savedTrees = trees, savedDirty = store.dirty, savedDead = store.dead
    store.volume.allocator.beginBatch()
    do throws(TaisceError) {
      for m in ordered {
        let before = try get(m.tree, m.key)
        switch m {
        case .insert(let tree, let key, let value):
          try set(tree, key, value)
        case .delete(let tree, let key):
          if before != nil { try remove(tree, key) }
        case .delta(let tree, let key, let delta):
          guard var value = before else { throw .missingKey }
          try Self.apply(delta, to: &value)
          try set(tree, key, value)
        }
      }
    } catch {
      trees = savedTrees
      store.dirty = savedDirty
      store.dead = savedDead
      store.volume.allocator.rollBack()
      throw error
    }
    store.volume.allocator.endBatch()
    pendingOps.append(IntentOp(messages: batch, allocated: staged, freed: []))
    if readers != nil {
      // Readers will see these blocks: never rewritten in place again.
      for e in staged { store.volume.allocator.pin(e) }
      publish()
    }
    staged = []
  }

  // MARK: Readers (S1f)

  /// Starts publishing snapshots for lock-free readers; returns their
  /// epochs. From here on, file blocks a reader can see aren't rewritten in
  /// place, and freed blocks wait in limbo for readers older than them.
  public mutating func enableReaders() -> EpochManager {
    if let r = readers { return r }
    let r = EpochManager()
    readers = r
    store.volume.allocator.pinFresh()
    publish()
    return r
  }

  /// Publishes the current state for readers.
  mutating func publish() {
    guard let r = readers else { return }
    retire(r.publish(Snapshot(trees: trees, dirty: store.dirty)), [])
  }

  /// Puts what readers may still see in limbo (with no readers, blocks are
  /// released at once), and releases whatever no reader can see any more.
  /// Back-pressure: with too much in limbo, waits for readers to move on.
  mutating func retire(_ snapshot: Snapshot?, _ blocks: [Extent]) {
    guard let r = readers else {
      for e in blocks { store.volume.allocator.release(retired: e) }
      return
    }
    if snapshot != nil || !blocks.isEmpty { limbo.append((r.current, snapshot, blocks)) }
    repeat {
      // Two advances release everything, if no reader holds either back.
      for _ in 0..<2 where limbo.last.map({ $0.epoch + 2 > r.current }) ?? false { r.tryAdvance() }
      let now = r.current
      var done = 0
      while done < limbo.count, limbo[done].epoch + 2 <= now {
        for e in limbo[done].blocks { store.volume.allocator.release(retired: e) }
        done += 1
      }
      if done > 0 { limbo.removeFirst(done) }
    } while limbo.count > Self.limboLimit
  }

  /// How many retirements wait in limbo (the readers' tests watch it).
  public var limboCount: Int { limbo.count }

  /// Freed blocks not yet available again: commits (and readers) give
  /// them back.
  public var reclaimable: UInt64 { store.volume.allocator.waitingCount }

  /// Makes every freed block available: a commit moves this group's frees
  /// to deferred and the last group's to retired, a second retires those,
  /// and the readers then let go of them all. What a writer does when it
  /// runs out of space with `reclaimable` blocks waiting.
  public mutating func reclaim() throws(TaisceError) {
    // Blocks held for a fall back come back only with a superblock written.
    try commitGroup(always: store.volume.allocator.fallbackCount > 0)
    try commitGroup()
    waitForReaders()
  }

  /// Whether blocks wait in limbo: space that readers will give back.
  public var hasLimboBlocks: Bool { limbo.contains { !$0.blocks.isEmpty } }

  /// Waits (spinning: readers' snapshots are short) until no reader holds
  /// anything in limbo, and releases it all.
  public mutating func waitForReaders() {
    while !limbo.isEmpty { retire(nil, []) }
  }

  // MARK: The intent log (S1e)

  /// File blocks the file system allocated for the batch it's about to apply.
  public mutating func noteAllocated(_ extents: [Extent]) { staged += extents }

  /// The batch failed: those blocks aren't the log's business. (A failed
  /// data change then writes back what it overwrote: that isn't durable
  /// yet either.)
  public mutating func dropStaged() {
    staged = []
    dataUnflushed = true
  }

  /// File blocks let go after the last batch, with their births.
  public mutating func noteFreed(_ freed: [Freed]) {
    guard !freed.isEmpty else { return }
    if pendingOps.isEmpty { pendingOps.append(IntentOp(messages: [], allocated: [], freed: [])) }
    pendingOps[pendingOps.count - 1].freed += freed
  }

  /// Makes everything applied durable without a group commit: a barrier
  /// after the file data already written, then the operations since the
  /// last commit or fsync to the intent log as one record, then a barrier.
  /// The first keeps a record from landing without the data it names. The
  /// blocks they allocated are pinned until the commit. If the log is
  /// full, it commits the group instead.
  ///
  /// A failed write or flush stops the engine: what reached the disk can't
  /// be known, and writing on could change blocks a record that did land
  /// names.
  public mutating func fsync() throws(TaisceError) {
    guard !stopped else { throw .readOnly }
    guard !pendingOps.isEmpty else {
      try flushData()
      return
    }
    let sb = store.volume.superblock
    let record = IntentLog.encode(IntentLog.Record(txg: sb.txg, seq: intentSeq, nextInode: nextInode, ops: pendingOps),
                                  key: store.volume.device.checksumKey)
    let blocks = UInt64(record.count / Layout.blockSize)
    guard intentAt + blocks <= sb.layout.intentBlocks else {
      try commitGroup()
      return
    }
    try flushData()
    do throws(TaisceError) {
      try store.volume.device.write(sb.layout.intentStart + intentAt, record)
      try store.volume.device.flush()
    } catch {
      stop()
      throw error
    }
    intentAt += blocks
    intentSeq += 1
    for op in pendingOps { for e in op.allocated { store.volume.allocator.pin(e) } }
    pendingOps = []
  }

  /// A barrier for the file data written since the last one, if any.
  mutating func flushData() throws(TaisceError) {
    guard dataUnflushed else { return }
    do throws(TaisceError) {
      try store.volume.device.flush()
    } catch {
      stop()
      throw error
    }
    dataUnflushed = false
  }

  /// Whether `e` lies in the volume's data.
  func inData(_ e: Extent) -> Bool {
    let layout = store.volume.superblock.layout
    return e.start >= layout.dataStart && e.start <= layout.dataEnd && e.count <= layout.dataEnd - e.start
  }

  /// Replays the intent records that build on the mounted superblock, in
  /// order, and commits them.
  ///
  /// Every logged allocation is claimed before any batch is replayed:
  /// replay has blocks free that the run didn't (nothing is deferred after
  /// a mount), so an earlier batch's new node could otherwise land on a
  /// block a later batch's file data is in. A block a batch freed and a
  /// later one allocated again stays claimed.
  mutating func replayIntentLog() throws(TaisceError) {
    let sb = store.volume.superblock
    let end = sb.layout.intentStart + sb.layout.intentBlocks
    var at = sb.layout.intentStart
    var seq: UInt64 = 0
    var ops: [IntentOp] = []
    while let (record, blocks) = try IntentLog.read(&store.volume.device, at: at, end: end, txg: sb.txg, seq: seq) {
      ops += record.ops
      nextInode = max(nextInode, record.nextInode)
      at += blocks
      seq += 1
    }
    guard seq > 0 else { return }
    // Every extent the records name, before any is used.
    for op in ops {
      for e in op.allocated where !inData(e) { throw .corrupt(.extent) }
      for f in op.freed where !inData(f.extent) { throw .corrupt(.extent) }
    }
    // What each batch lets go for good: what no later one allocated again,
    // and each block once. In runs, from the last batch back, so what the
    // records name costs what it takes to hold them, not a word a block.
    var allocated = BlockRuns(), released = BlockRuns()
    var releases = [[(extent: Extent, birth: UInt64)]](repeating: [], count: ops.count)
    for i in ops.indices.reversed() {
      for f in ops[i].freed {
        for gap in allocated.gaps(f.extent) {
          for run in released.gaps(gap) {
            releases[i].append((run, f.birth))
            released.insert(run)
          }
        }
      }
      for e in ops[i].allocated { allocated.insert(e) }
    }
    for run in allocated.runs { store.volume.allocator.claim(run) }
    for (i, op) in ops.enumerated() {
      // A snapshot the record takes sees what the record's own copies let
      // go (as `takeSnapshot` has it); one it deletes no longer does.
      var deleted = false
      for m in op.messages where m.tree == Self.snapshotTree {
        if case .insert(_, let key, _) = m, key.count == 8 {
          store.newestSnapshot = max(store.newestSnapshot, Self.bigEndianID(key))
        }
        if case .delete = m { deleted = true }
      }
      try apply(op.messages)
      if deleted { store.newestSnapshot = try snapshots().last?.txg ?? 0 }
      for r in releases[i] { store.release(r.extent, birth: r.birth) }
    }
    // Even if the records changed nothing: only a new txg retires them.
    try commitGroup(always: true)
  }

  static func apply(_ delta: Delta, to value: inout [UInt8]) throws(TaisceError) {
    switch delta {
    case .put(let offset, let bytes):
      guard offset >= 0, offset + bytes.count <= value.count else { throw .badDelta }
      value.put(bytes: bytes, at: offset)
    case .add(let offset, let n):
      guard offset >= 0, offset + 8 <= value.count else { throw .badDelta }
      value.put(value.get(UInt64.self, at: offset) &+ n, at: offset)
    }
  }

  mutating func set(_ id: UInt64, _ key: [UInt8], _ value: [UInt8]) throws(TaisceError) {
    var t = treeIndex(id)
    if !t.found {
      trees.insert((id, BTree(), true), at: t.at)
      t.found = true
    }
    var tree = trees[t.at].tree
    try tree.insert(key, value, &store)
    if tree != trees[t.at].tree { trees[t.at] = (id, tree, true) }
  }

  mutating func remove(_ id: UInt64, _ key: [UInt8]) throws(TaisceError) {
    let t = treeIndex(id)
    guard t.found else { return }
    var tree = trees[t.at].tree
    try tree.delete(key, &store)
    if tree != trees[t.at].tree { trees[t.at] = (id, tree, true) }
  }

  // MARK: Committing

  /// Blocks the next commit will write (an estimate: the catalog may add a few).
  public var pendingBlocks: Int { store.dirtyCount * Layout.nodeBlocks }

  /// Whether anything was changed since the last commit. (With nothing
  /// changed a commit may still write a superblock, for the blocks the last
  /// one let go.)
  var hasChanges: Bool {
    let sb = store.volume.superblock
    return store.dirtyCount > 0 || dataWritten || catalog.root != sb.catalogRoot || nextInode != sb.nextInode
      || trees.contains { $0.changed }
  }

  /// Makes every applied transaction durable, by superblock flip. Each
  /// changed tree is written bottom-up to its new blocks (its nodes taking
  /// checksums), its root pointer goes into the catalog, and the catalog is
  /// written last; then the volume writes the bitmap, a barrier, the
  /// superblock naming the catalog's root, and a barrier. File data written
  /// for the group is made durable by that first barrier too.
  public mutating func commitGroup() throws(TaisceError) { try commitGroup(always: false) }

  /// Replaces an encrypted volume's keybag, and commits.
  mutating func setKeybag(_ keybag: Keybag) throws(TaisceError) {
    guard store.volume.superblock.keybag != nil else { throw .invalid }
    store.volume.setKeybag(keybag)
    try commitGroup(always: true)
  }

  /// `always`: write a superblock even if nothing changed (after replay,
  /// so the new txg leaves the intent records behind).
  mutating func commitGroup(always: Bool) throws(TaisceError) {
    guard !stopped else { throw .readOnly }
    let written: [(block: UInt64, bytes: [UInt8])]
    do {
      written = try prepareCommit()
    } catch .noSpace where hasLimboBlocks {
      // Back-pressure, as in `apply`: the catalog's copies need space that
      // readers will give back.
      waitForReaders()
      written = try prepareCommit()
    }
    let sb = store.volume.superblock
    // Nothing to commit only if nothing changed and no freed block waits on
    // a commit: moving held and deferred blocks on without a new superblock
    // would let a fallback to the previous one find them reused.
    let a = store.volume.allocator
    guard always || !written.isEmpty || dataWritten || catalog.root != sb.catalogRoot || nextInode != sb.nextInode
      || a.heldCount > 0 || a.deferredCount > 0
    else {
      retire(nil, store.volume.allocator.groupCommitted())
      pendingOps = []
      return
    }
    let root = catalog.root, inode = nextInode
    let retired: [Extent]
    do {
      for (block, bytes) in written { try store.volume.device.write(block, bytes) }
      store.written()
      retired = try store.volume.commit { sb in
        sb.catalogRoot = root
        sb.nextInode = inode
      }
    } catch {
      stopped = true
      throw error
    }
    retire(nil, retired)
    publish()
    dataWritten = false
    dataUnflushed = false
    txg = store.volume.superblock.txg + 1
    // The new txg leaves every intent record behind.
    pendingOps = []
    intentAt = 0
    intentSeq = 0
  }

  /// A commit's work in memory: each changed tree's nodes take their
  /// checksums and the catalog takes its roots. Returns the nodes to write.
  /// All or nothing, like a batch: on failure the trees, catalog, nodes and
  /// allocator are as they were.
  ///
  /// Blocks let go that a snapshot sees go on the deadlist first. Putting
  /// them there, and the catalog's copies, can let go more such blocks
  /// (nodes the group hadn't yet copied), so it goes round until a round
  /// lets go of none: each round copies only nodes not yet copied.
  mutating func prepareCommit() throws(TaisceError) -> [(block: UInt64, bytes: [UInt8])] {
    let savedTrees = trees, savedCatalog = catalog, savedDirty = store.dirty, savedDead = store.dead
    store.volume.allocator.beginBatch()
    store.volume.allocator.reserveOpen = true  // the reserve is for this
    defer { store.volume.allocator.reserveOpen = false }
    var written: [(block: UInt64, bytes: [UInt8])] = []
    var rounds = 0
    do throws(TaisceError) {
      repeat {
        let dead = store.dead
        store.dead = []
        for d in dead { try set(Self.deadlist, Self.deadKey(txg, d.birth, d.extent.start), Self.u64(d.extent.count)) }
        for i in trees.indices where trees[i].changed {
          try trees[i].tree.write(&store, txg: txg, &written)
          let key = Self.idKey(trees[i].id)
          if trees[i].tree.isEmpty {
            try catalog.delete(key, &store)
          } else {
            try catalog.insert(key, trees[i].tree.root.encode(), &store)
          }
          trees[i].changed = false
        }
        rounds += 1
      } while !store.dead.isEmpty
      try catalog.write(&store, txg: txg, &written)
    } catch {
      trees = savedTrees
      catalog = savedCatalog
      store.dirty = savedDirty
      store.dead = savedDead
      store.volume.allocator.rollBack()
      throw error
    }
    store.volume.allocator.endBatch()
    // A node written in an earlier round and changed in a later one: its
    // last bytes alone.
    if rounds > 1 {
      var last: [(block: UInt64, bytes: [UInt8])] = []
      for w in written.reversed() where !last.contains(where: { $0.block == w.block }) { last.append(w) }
      written = last.reversed()
    }
    return written
  }

  /// Every block metadata lives in: each node's four blocks, in every tree
  /// and the catalog (scrub reads them all; the corruption tests flip them).
  public mutating func nodeBlocks() throws(TaisceError) -> [UInt64] {
    var firsts = try catalog.nodeBlocks(&store)
    for t in trees { firsts += try t.tree.nodeBlocks(&store) }
    return firsts.flatMap { b in (0..<UInt64(Layout.nodeBlocks)).map { b + $0 } }
  }

  /// Every tree's invariants, and that the blocks in use are exactly the
  /// reserved ones, the trees' nodes and `dataBlocks` (the file system's
  /// extents): nothing leaked, nothing shared.
  public mutating func check(dataBlocks: UInt64 = 0) throws(TaisceError) -> (entries: Int, nodes: Int) {
    var entries = 0, nodes = try catalog.check(&store).nodes
    for t in trees {
      let s = try t.tree.check(&store)
      entries += s.entries
      nodes += s.nodes
    }
    // Blocks only snapshots see: on the deadlist, or bound for it.
    var dead: UInt64 = 0
    for (key, value) in try scan(Self.deadlist, from: []) {
      guard key.count == 24, value.count == 8 else { throw .corrupt(.catalog) }
      let e = Extent(start: Self.bigEndianID(Array(key[16...])), count: value.get(UInt64.self, at: 0))
      guard inData(e), dead <= store.volume.allocator.blockCount else { throw .corrupt(.catalog) }
      dead += e.count
    }
    for d in store.dead { dead += d.extent.count }
    let a = store.volume.allocator
    let used = a.blockCount - a.freeCount
    guard used == store.volume.superblock.layout.reserved + UInt64(nodes * Layout.nodeBlocks) + dataBlocks + dead else {
      throw .corrupt(.leakedBlocks)
    }
    // Nothing a snapshot sees is free.
    for s in try snapshots() {
      for t in try [(id: UInt64(0), tree: BTree(root: s.catalog), changed: false)] + snapshotTrees(s) {
        for b in try t.tree.nodeBlocks(&store) {
          for k in 0..<UInt64(Layout.nodeBlocks) where !a.isUsed(b + k) { throw .corrupt(.tree(.blockNotAllocated)) }
        }
      }
    }
    return (entries, nodes)
  }
}

/// A snapshot (S2): the volume as group `txg` committed it, kept until
/// deleted. `name` is the caller's (fs(4)'s date).
public struct SnapshotRecord: Equatable, Sendable {
  public var txg: UInt64
  public var time: UInt64
  public var catalog: NodePointer
  public var name: [UInt8]

  func encode() -> [UInt8] {
    var v = [UInt8](repeating: 0, count: 8 + NodePointer.size + 1)
    v.put(time, at: 0)
    catalog.put(into: &v, at: 8)
    v[8 + NodePointer.size] = UInt8(name.count)
    return v + name
  }

  static func decode(txg: UInt64, _ v: [UInt8]) throws(TaisceError) -> SnapshotRecord {
    let at = 8 + NodePointer.size
    guard v.count > at, v.count == at + 1 + Int(v[at]) else { throw .corrupt(.catalog) }
    return SnapshotRecord(txg: txg, time: v.get(UInt64.self, at: 0), catalog: NodePointer.get(v, at: 8),
                          name: Array(v[(at + 1)...]))
  }
}

// MARK: Snapshots (S2)

/// A snapshot is a record of a committed group's catalog root: nothing is
/// copied. A block the live volume lets go that the newest snapshot sees
/// (born at or before it) isn't freed but put on the deadlist, keyed by
/// the group that let it go, then its birth (gefs's and ZFS's deadlists,
/// filesystem.md §3). So the blocks snapshot N alone kept are those let
/// go after the snapshot before it, and up to N. Deleting a snapshot S
/// frees, of those the next one kept, the ones born after the snapshot
/// before S: S alone saw them. No block carries a count.
extension Engine {
  /// The snapshots, by txg; and the deadlist, by (group let go, birth,
  /// block). Past any tree the file system uses.
  static var snapshotTree: UInt64 { 0xFFFF_FFFF_FFFF_FF00 }
  static var deadlist: UInt64 { 0xFFFF_FFFF_FFFF_FF01 }

  static func u64(_ v: UInt64) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 8)
    b.put(v, at: 0)
    return b
  }

  static func deadKey(_ freedIn: UInt64, _ birth: UInt64, _ block: UInt64) -> [UInt8] {
    idKey(freedIn) + idKey(birth) + idKey(block)
  }

  /// Every snapshot, oldest first.
  public mutating func snapshots() throws(TaisceError) -> [SnapshotRecord] {
    var out: [SnapshotRecord] = []
    for (key, value) in try scan(Self.snapshotTree, from: []) {
      guard key.count == 8 else { throw .corrupt(.catalog) }
      out.append(try SnapshotRecord.decode(txg: Self.bigEndianID(key), value))
    }
    return out
  }

  /// A snapshot's trees, as its catalog holds them, for reading.
  public mutating func snapshotTrees(_ s: SnapshotRecord) throws(TaisceError)
    -> [(id: UInt64, tree: BTree, changed: Bool)]
  {
    var out: [(id: UInt64, tree: BTree, changed: Bool)] = []
    for (key, value) in try BTree(root: s.catalog).scan(from: [], &store) {
      guard key.count == 8, value.count == NodePointer.size else { throw .corrupt(.catalog) }
      out.append((Self.bigEndianID(key), BTree(root: NodePointer.get(value, at: 0)), false))
    }
    return out
  }

  /// Commits what's applied, then keeps the volume as that group left it,
  /// as snapshot `name`, and commits that.
  @discardableResult
  public mutating func takeSnapshot(name: [UInt8], now: UInt64) throws(TaisceError) -> SnapshotRecord {
    guard name.count <= 255 else { throw .tooLarge }
    try commitGroup()
    let sb = store.volume.superblock
    let s = SnapshotRecord(txg: sb.txg, time: now, catalog: sb.catalogRoot, name: name)
    let newest = store.newestSnapshot
    store.newestSnapshot = s.txg  // what the record's own copies let go, it sees
    do throws(TaisceError) {
      try apply([.insert(tree: Self.snapshotTree, key: Self.idKey(s.txg), value: s.encode())])
      try commitGroup()
    } catch {
      if (try? snapshots().last?.txg) != s.txg { store.newestSnapshot = newest }
      throw error
    }
    return s
  }

  /// Deletes the snapshot of group `txg`, freeing what it alone kept, and
  /// commits. `notFound` if there's none.
  public mutating func deleteSnapshot(txg: UInt64) throws(TaisceError) {
    try commitGroup()
    let all = try snapshots()
    guard let i = all.firstIndex(where: { $0.txg == txg }) else { throw .notFound }
    let before = i > 0 ? all[i - 1].txg : 0
    let after = i + 1 < all.count ? all[i + 1].txg : nil
    // The next one's: let go after this snapshot, up to it.
    var batch: [Message] = [.delete(tree: Self.snapshotTree, key: Self.idKey(txg))]
    var freed: [Extent] = []
    let to = after.map { Self.deadKey($0 + 1, 0, 0) }
    for (key, value) in try scan(Self.deadlist, from: Self.deadKey(txg + 1, 0, 0), to: to) {
      guard key.count == 24, value.count == 8 else { throw .corrupt(.catalog) }
      let birth = Self.bigEndianID(Array(key[8..<16]))
      guard birth > before else { continue }
      batch.append(.delete(tree: Self.deadlist, key: key))
      let e = Extent(start: Self.bigEndianID(Array(key[16...])), count: value.get(UInt64.self, at: 0))
      guard inData(e) else { throw .corrupt(.catalog) }
      freed.append(e)
    }
    // Space is what this gives back: the reserve covers its copies.
    store.volume.allocator.reserveOpen = true
    defer { store.volume.allocator.reserveOpen = false }
    let newest = store.newestSnapshot
    if after == nil { store.newestSnapshot = before }
    do throws(TaisceError) {
      try apply(batch)
    } catch {
      store.newestSnapshot = newest
      throw error
    }
    // The deletion never goes to the intent log: a record of it without
    // the frees, replayed, would leak them. If the commit below fails, it
    // waits for the next one, with the frees.
    pendingOps = []
    for e in freed { store.volume.allocator.free(e) }
    // Not through the intent log: the frees aren't in its records.
    try commitGroup(always: true)
  }
}

// MARK: Repair

extension Engine {
  /// Rebuilds the bitmap of the volume's newest group from its trees, for
  /// a volume that doesn't mount because the bitmap fails its checksum
  /// (`.corrupt(.bitmapChecksum)`). What is in use is what `check` counts:
  /// the reserved regions, every tree's nodes, the files' extents and the
  /// deadlist. The group, its trees and its intent records stay as they
  /// are; no older group is taken. True if it wrote anything.
  ///
  /// Every node read is checked against its checksum, and nothing is
  /// written unless the walk completes with no block used twice. The
  /// device must not be mounted, and for an encrypted volume it must be
  /// sealed with the volume's key.
  public static func rebuildBitmap(_ device: inout Device) throws(TaisceError) -> Bool {
    let superblock = try Volume<Device>.newestSuperblock(&device)
    guard superblock.keybag == nil || device.checksumKey != nil else { throw .locked }
    guard superblock.keybag != nil || device.checksumKey == nil else { throw .invalid }
    let layout = superblock.layout
    var used = Allocator(blockCount: layout.blockCount, reserved: layout.dataStart, reservedTail: Layout.ringSlots)
    var e = try Engine(Store(Volume(device: device, superblock: superblock, allocator: used)))
    func claim(_ extent: Extent) throws(TaisceError) {
      guard e.inData(extent) else { throw .corrupt(.extent) }
      for b in extent.start..<extent.end where used.isUsed(b) { throw .corrupt(.leakedBlocks) }
      used.claim(extent)
    }
    let catalog = e.catalog
    var nodes = try catalog.nodeBlocks(&e.store)
    for t in e.trees { nodes += try t.tree.nodeBlocks(&e.store) }
    for block in nodes { try claim(Extent(start: block, count: UInt64(Layout.nodeBlocks))) }
    var files: [Extent] = []
    try e.root(FSKey.tree)?.scan(from: [], &e.store) { (k: Span<UInt8>, v: Span<UInt8>) throws(TaisceError) in
      guard k.count == 17, k[8] == FSKey.extent else { return }
      let x = try FileExtent.decode(start: FSKey.readU64(BTree.bytes(k), at: 9), BTree.bytes(v))
      files.append(Extent(start: x.physical, count: x.count))
    }
    for extent in files { try claim(extent) }
    for (key, value) in try e.scan(deadlist, from: []) {
      guard key.count == 24, value.count == 8 else { throw .corrupt(.catalog) }
      try claim(Extent(start: bigEndianID(Array(key[16...])), count: value.get(UInt64.self, at: 0)))
    }
    // As `check`: what a snapshot sees must be among them.
    for s in try e.snapshots() {
      for t in try [(id: UInt64(0), tree: BTree(root: s.catalog), changed: false)] + e.snapshotTrees(s) {
        for b in try t.tree.nodeBlocks(&e.store) where !used.isUsed(b) { throw .corrupt(.tree(.blockNotAllocated)) }
      }
    }

    let key = device.checksumKey
    let checksum = used.checksum(key: key)
    let region = layout.bitmapStart(txg: superblock.txg)
    let onDisk = try device.read(region, count: Int(layout.bitmapBlocks))
    var current = try Allocator(blockCount: layout.blockCount, bitmap: onDisk)
    if checksum == superblock.bitmapChecksum && current.checksum(key: key) == checksum { return false }
    for (index, bytes) in used.allBlocks() { try device.write(region + index, bytes) }
    try device.flush()
    if checksum != superblock.bitmapChecksum {
      // The same group's superblock with the bitmap's new checksum: the
      // head copy, then the footer's, so one is always whole.
      var next = superblock
      next.bitmapChecksum = checksum
      let block = next.encode(key: key)
      try device.write(layout.headSlot(txg: next.txg), block)
      try device.flush()
      try device.write(layout.footerSlot(txg: next.txg), block)
      try device.flush()
    }
    return true
  }
}

/// Runs of blocks, sorted, none touching: what intent records name, held
/// by the run rather than the block.
struct BlockRuns {
  private(set) var runs: [Extent] = []

  /// The first run that ends past `block`.
  private func first(endingPast block: UInt64) -> Int {
    var lo = 0, hi = runs.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if runs[mid].end <= block { lo = mid + 1 } else { hi = mid }
    }
    return lo
  }

  /// The parts of `e` in no run.
  func gaps(_ e: Extent) -> [Extent] {
    var out: [Extent] = []
    var at = e.start
    var i = first(endingPast: at)
    while at < e.end {
      let next = i < runs.count ? runs[i].start : e.end
      if next > at { out.append(Extent(start: at, count: min(next, e.end) - at)) }
      guard i < runs.count else { break }
      at = max(at, runs[i].end)
      i += 1
    }
    return out
  }

  /// Adds `e`, joining the runs it meets.
  mutating func insert(_ e: Extent) {
    guard e.count > 0 else { return }
    var start = e.start, end = e.end
    var i = first(endingPast: e.start)
    if i > 0 && runs[i - 1].end == start { i -= 1 }
    var j = i
    while j < runs.count && runs[j].start <= end {
      start = min(start, runs[j].start)
      end = max(end, runs[j].end)
      j += 1
    }
    runs.replaceSubrange(i..<j, with: [Extent(start: start, count: end - start)])
  }
}
