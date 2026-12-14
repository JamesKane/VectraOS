// SPDX-License-Identifier: BSD-3-Clause

import Synchronization

/// Send and receive (S2, D153 §2): a volume's changes from one snapshot to
/// another, as a stream another volume applies.
///
/// The stream is logical, not blocks: the sender walks the two snapshots'
/// file trees, skipping every leaf both share (equal pointers, so equal
/// bytes), and sends each node whose keys differ, whole but for its data,
/// of which only the blocks whose checksums differ. The receiver applies
/// it with ordinary operations, so its own indices, journal and live
/// queries follow, and writes with its own key. Records, each a kind u8, a
/// length u32 and its payload (integers little-endian), of this stream's
/// version 2:
///
///     header     "TSnd" u32, version u32 (2), the sender volume's uuid
///                (16), the txg sent from (0: everything) and to
///     node       ino, type u8, whether it was in the snapshot sent from
///                (u8), mode u32, mtime u64, size u64, the symlink's target
///                (u32 length, bytes)
///     name       one of the node's names: its directory u64 and the name
///                (u16 length)
///     attribute  one of its attributes: name (u16 length), kind u8, value
///     data       ino, offset u64, the bytes there (a node's, after it)
///     gone       ino: in the first snapshot, not in the second
///     end        how many node and gone records came before it
///
/// Each kind's payload has a largest length, checked as soon as the length
/// is read. Attributes named `sys:sent-` are the receiver's own, never
/// sent, and refused in a stream.
public enum SendRecord {
  static let magic: UInt32 = 0x646E_5354  // "TSnd"
  static let version: UInt32 = 2
  static let header: UInt8 = 1, node: UInt8 = 2, data: UInt8 = 3, gone: UInt8 = 4, end: UInt8 = 5
  static let name: UInt8 = 6, attribute: UInt8 = 7
  /// Blocks in one data record, at most.
  static let dataBlocks = 16
  /// The largest attribute value (`FileSystem.maxAttribute`).
  static var maxAttribute: Int { 16 << 20 }
  /// A received node's receive directory (its inode here), sender (the
  /// volume's uuid) and inode there, indexed (`indexLookup`).
  public static let sentIno = Array("sys:sent-ino".utf8)
  /// On a directory received into: the sender's uuid and the txg it holds.
  public static let sentFrom = Array("sys:sent-from".utf8)
  public static let sentTxg = Array("sys:sent-txg".utf8)
  /// On it too: the txg of this volume's snapshot taken after that stream,
  /// which the next is compared with.
  public static let sentBase = Array("sys:sent-base".utf8)
  /// On it while a stream's nodes are being put in place: that stream's
  /// sender and txgs, so that the same one can finish.
  static let sentFinishing = Array("sys:sent-finishing".utf8)
  static let ours = Array("sys:sent-".utf8)

  static func isOurs(_ name: [UInt8]) -> Bool { name.count >= ours.count && Array(name[..<ours.count]) == ours }

  /// The longest payload of a record of `kind`; -1 for no kind of ours.
  static func limit(_ kind: UInt8) -> Int {
    switch kind {
    case header: 40
    case node: 34 + BTree.maxValue
    case data: 16 + dataBlocks * Layout.blockSize
    case gone, end: 8
    case name: 8 + 2 + 255
    case attribute: 2 + 255 + 1 + maxAttribute
    default: -1
    }
  }
}

/// Little-endian encoding into a record.
struct RecordWriter {
  var b: [UInt8] = []
  mutating func u8(_ v: UInt8) { b.append(v) }
  mutating func u16(_ v: UInt16) { for i in 0..<2 { b.append(UInt8(truncatingIfNeeded: v >> (8 * UInt16(i)))) } }
  mutating func u32(_ v: UInt32) { for i in 0..<4 { b.append(UInt8(truncatingIfNeeded: v >> (8 * UInt32(i)))) } }
  mutating func u64(_ v: UInt64) { for i in 0..<8 { b.append(UInt8(truncatingIfNeeded: v >> (8 * UInt64(i)))) } }
  mutating func bytes(_ v: [UInt8]) {
    u32(UInt32(v.count))
    b += v
  }
  mutating func name(_ v: [UInt8]) {
    u16(UInt16(v.count))
    b += v
  }

  static func record(_ kind: UInt8, _ body: (inout RecordWriter) -> Void) -> [UInt8] {
    var w = RecordWriter()
    body(&w)
    var out = RecordWriter()
    out.u8(kind)
    out.u32(UInt32(w.b.count))
    return out.b + w.b
  }
}

struct RecordReader {
  let b: [UInt8]
  var at = 0
  mutating func u8() throws(TaisceError) -> UInt8 {
    guard at < b.count else { throw .invalid }
    defer { at += 1 }
    return b[at]
  }
  mutating func u16() throws(TaisceError) -> UInt16 {
    guard at + 2 <= b.count else { throw .invalid }
    defer { at += 2 }
    return b.get(UInt16.self, at: at)
  }
  mutating func u32() throws(TaisceError) -> UInt32 {
    guard at + 4 <= b.count else { throw .invalid }
    defer { at += 4 }
    return b.get(UInt32.self, at: at)
  }
  mutating func u64() throws(TaisceError) -> UInt64 {
    guard at + 8 <= b.count else { throw .invalid }
    defer { at += 8 }
    return b.get(UInt64.self, at: at)
  }
  mutating func take(_ n: Int) throws(TaisceError) -> [UInt8] {
    guard n >= 0, at + n <= b.count else { throw .invalid }
    defer { at += n }
    return Array(b[at..<(at + n)])
  }
  mutating func bytes() throws(TaisceError) -> [UInt8] { try take(Int(try u32())) }
  mutating func name() throws(TaisceError) -> [UInt8] { try take(Int(try u16())) }
}

/// A snapshot a stream reads, or a receive compares with, kept from
/// deletion until released.
final class SendHold: Sendable {
  let from: UInt64?
  let to: UInt64
  let released = Atomic<Bool>(false)
  init(from: UInt64?, to: UInt64) {
    self.from = from
    self.to = to
  }
}

/// A hold on snapshots: released when its last copy goes.
final class SendLease: Sendable {
  let hold: SendHold
  init(_ hold: SendHold) { self.hold = hold }
  deinit { hold.released.store(true, ordering: .releasing) }
}

/// A stream being sent: what's left to send of it. Until it has ended, or
/// is dropped, its snapshots can't be deleted (`busy`).
public struct SendStream: Sendable {
  public let from: SnapshotRecord?
  public let to: SnapshotRecord
  let uuid: [UInt8]
  /// The nodes whose keys may differ, in order, and the next to send.
  let inos: [UInt64]
  var next = 0
  /// The two snapshots' trees, their catalogs read once.
  let fromTrees: [(id: UInt64, tree: BTree, changed: Bool)]?
  let toTrees: [(id: UInt64, tree: BTree, changed: Bool)]
  /// Encoded; read as far as `outAt`.
  var out: [UInt8] = []
  var outAt = 0
  var started = false
  public internal(set) var ended = false
  /// The current node's names, attributes and blocks still to send, each
  /// from its index on.
  var of: UInt64 = 0
  var names: [(dir: UInt64, name: [UInt8])] = []
  var namesAt = 0
  var attributes: [[UInt8]] = []
  var attributesAt = 0
  var blocks: [UInt64] = []
  var blocksAt = 0
  var records: UInt64 = 0
  let lease: SendLease
}

extension FileSystem {
  /// A stream of the changes from snapshot `from` (nil: from nothing) to
  /// `to`, for `read(_:max:)`.
  public mutating func send(from: SnapshotRecord?, to: SnapshotRecord) throws(TaisceError) -> SendStream {
    if let from { guard from.txg < to.txg else { throw .invalid } }
    let fromTrees = try from.map { (s: SnapshotRecord) throws(TaisceError) in try engine.snapshotTrees(s) }
    let toTrees = try engine.snapshotTrees(to)
    let before = fromTrees?.first { $0.id == FSKey.tree }?.tree ?? BTree()
    let after = toTrees.first { $0.id == FSKey.tree }?.tree ?? BTree()
    // The leaves either has that the other hasn't: only their keys can
    // differ.
    func sorted(_ p: [NodePointer]) -> [NodePointer] {
      p.sorted { $0.block != $1.block ? $0.block < $1.block : $0.checksum.a < $1.checksum.a }
    }
    let a = sorted(try before.leaves(&engine.store)), b = sorted(try after.leaves(&engine.store))
    func has(_ list: [NodePointer], _ p: NodePointer) -> Bool {
      var lo = 0, hi = list.count
      while lo < hi {
        let mid = (lo + hi) / 2
        let m = list[mid]
        if m.block < p.block || (m.block == p.block && m.checksum.a < p.checksum.a) { lo = mid + 1 } else { hi = mid }
      }
      return lo < list.count && list[lo] == p
    }
    var inos: [UInt64] = []
    for (list, other) in [(a, b), (b, a)] {
      for p in list where !has(other, p) {
        let n = try engine.store.node(p)
        for i in 0..<n.count { inos.append(FSKey.readU64(n.key(i), at: 0)) }
      }
    }
    inos.sort()
    var unique: [UInt64] = []
    for i in inos where unique.last != i { unique.append(i) }
    return SendStream(from: from, to: to, uuid: engine.store.volume.superblock.uuid, inos: unique,
                      fromTrees: fromTrees, toTrees: toTrees, lease: hold(from: from?.txg, to: to.txg))
  }

  /// The stream's next bytes, at most `max`; none once it has all been read.
  public mutating func read(_ s: inout SendStream, max: Int) throws(TaisceError) -> [UInt8] {
    while s.out.count - s.outAt < max && !s.ended { try produce(&s) }
    let n = Swift.min(max, s.out.count - s.outAt)
    let bytes = Array(s.out[s.outAt..<(s.outAt + n)])
    s.outAt += n
    // Dropped once it's the larger part, so each byte moves once or so.
    if s.outAt == s.out.count || s.outAt > s.out.count / 2 {
      s.out.removeFirst(s.outAt)
      s.outAt = 0
    }
    return bytes
  }

  /// Encodes the stream's next record.
  mutating func produce(_ s: inout SendStream) throws(TaisceError) {
    if !s.started {
      s.started = true
      s.out += RecordWriter.record(SendRecord.header) { w in
        w.u32(SendRecord.magic)
        w.u32(SendRecord.version)
        w.b += s.uuid
        w.u64(s.from?.txg ?? 0)
        w.u64(s.to.txg)
      }
      return
    }
    if s.namesAt < s.names.count {
      let (dir, name) = s.names[s.namesAt]
      s.namesAt += 1
      s.out += RecordWriter.record(SendRecord.name) { w in
        w.u64(dir)
        w.name(name)
      }
      return
    }
    if s.attributesAt < s.attributes.count {
      let name = s.attributes[s.attributesAt], ino = s.of
      s.attributesAt += 1
      let value = try withTrees(s.toTrees) { (v: inout Self) throws(TaisceError) in try v.attribute(ino, name) }
      if let value {
        s.out += RecordWriter.record(SendRecord.attribute) { w in
          w.name(name)
          w.u8(value.kind.rawValue)
          w.b += value.payload()
        }
      }
      return
    }
    let bs = UInt64(Self.blockSize)
    if s.blocksAt < s.blocks.count {
      // A run of consecutive blocks, read from the snapshot sent to.
      let at = s.blocksAt
      var run = 1
      while at + run < s.blocks.count, run < SendRecord.dataBlocks, s.blocks[at + run] == s.blocks[at + run - 1] + 1 {
        run += 1
      }
      let first = s.blocks[at], ino = s.of
      s.blocksAt += run
      let bytes = try withTrees(s.toTrees) { (v: inout Self) throws(TaisceError) in
        try v.read(ino, offset: first * bs, count: run * Self.blockSize)
      }
      if !bytes.isEmpty {
        s.out += RecordWriter.record(SendRecord.data) { w in
          w.u64(ino)
          w.u64(first * bs)
          w.b += bytes
        }
      }
      return
    }
    guard s.next < s.inos.count else {
      s.out += RecordWriter.record(SendRecord.end) { w in w.u64(s.records) }
      s.ended = true
      // Everything is encoded: the snapshots aren't read again.
      s.lease.hold.released.store(true, ordering: .releasing)
      return
    }
    let ino = s.inos[s.next]
    s.next += 1
    // Its keys in each snapshot: alike, it hasn't changed.
    let range = (FSKey.make(ino, 0), FSKey.make(ino + 1, 0))
    var old: [(key: [UInt8], value: [UInt8])] = []
    var inOld = false
    var oldSums: [(block: UInt64, sum: Checksum)] = []
    if let trees = s.fromTrees {
      try withTrees(trees) { (v: inout Self) throws(TaisceError) in
        old = try v.scan(FSKey.tree, from: range.0, to: range.1)
        inOld = try Self.isLive(&v, ino)
        oldSums = try Self.blockSums(&v, ino)
      }
    }
    var record: [UInt8] = []
    var names: [(dir: UInt64, name: [UInt8])] = []
    var attributes: [[UInt8]] = []
    var blocks: [UInt64] = []
    var gone = false
    try withTrees(s.toTrees) { (v: inout Self) throws(TaisceError) in
      let new = try v.scan(FSKey.tree, from: range.0, to: range.1)
      guard old.count != new.count || zip(old, new).contains(where: { $0.key != $1.key || $0.value != $1.value }) else {
        return
      }
      guard try Self.isLive(&v, ino) else {
        gone = inOld
        return
      }
      let n = try v.stat(ino)
      let target = n.type == .symlink ? try v.readlink(ino) : []
      names = ino == Self.root ? [] : try v.names(ino)
      attributes = try v.attributes(ino).map { $0.name }.filter { !SendRecord.isOurs($0) }
      record = RecordWriter.record(SendRecord.node) { w in
        w.u64(ino)
        w.u8(n.type.rawValue)
        w.u8(inOld ? 1 : 0)
        w.u32(n.mode)
        w.u64(n.mtime)
        w.u64(n.size)
        w.bytes(target)
      }
      guard n.type == .file else { return }
      // The blocks whose checksums differ, holes included (as zeros): only
      // mapped ones can, however large the file.
      let newSums = try Self.blockSums(&v, ino)
      blocks = Self.differing(newSums, oldSums, below: Self.blockCount(n.size))
    }
    if gone {
      s.out += RecordWriter.record(SendRecord.gone) { w in w.u64(ino) }
      s.records += 1
    }
    guard !record.isEmpty else { return }
    s.out += record
    s.records += 1
    s.of = ino
    s.names = names
    s.namesAt = 0
    s.attributes = attributes
    s.attributesAt = 0
    s.blocks = blocks
    s.blocksAt = 0
  }

  /// The blocks under `count` mapped differently by `a` and `b`, each in
  /// block order.
  static func differing(_ a: [(block: UInt64, sum: Checksum)], _ b: [(block: UInt64, sum: Checksum)], below count: UInt64)
    -> [UInt64]
  {
    var out: [UInt64] = []
    var i = 0, j = 0
    while i < a.count || j < b.count {
      let x = i < a.count ? a[i].block : UInt64.max, y = j < b.count ? b[j].block : UInt64.max
      let block = Swift.min(x, y)
      guard block < count else { break }
      if x != y || a[i].sum != b[j].sum { out.append(block) }
      if x == block { i += 1 }
      if y == block { j += 1 }
    }
    return out
  }

  /// Whether a node is in a snapshot with a name (an open file's orphan,
  /// with none, isn't sent).
  static func isLive(_ v: inout Self, _ ino: UInt64) throws(TaisceError) -> Bool {
    do throws(TaisceError) {
      let n = try v.stat(ino)
      return ino == root || n.links > 0
    } catch .notFound {
      return false
    }
  }

  /// A file's mapped blocks and their checksums, in order.
  static func blockSums(_ v: inout Self, _ ino: UInt64) throws(TaisceError) -> [(block: UInt64, sum: Checksum)] {
    var out: [(block: UInt64, sum: Checksum)] = []
    for e in try v.storedExtents(ino, 0, UInt64.max) {
      for (k, sum) in e.checksums.enumerated() { out.append((e.start + UInt64(k), sum)) }
    }
    return out
  }
}

// MARK: Receiving

/// A stream being received into a directory: its records as they come.
public struct Receiver: Sendable {
  /// The directory received into, and the staging directory in it, where
  /// nodes wait to be put in place.
  public let dir: UInt64
  var staging: UInt64 = 0
  var buffer: [UInt8] = []
  public internal(set) var uuid: [UInt8] = []
  public internal(set) var from: UInt64 = 0
  public internal(set) var to: UInt64 = 0
  var started = false
  public internal(set) var done = false
  /// This volume's snapshot taken after the last stream, which this one's
  /// changes are compared with (nil: a whole stream).
  var base: SnapshotRecord?
  /// Its trees, its catalog read once; while the receiver lives, or until
  /// `done`, it can't be deleted.
  var baseTrees: [(id: UInt64, tree: BTree, changed: Bool)] = []
  var lease: SendLease?
  /// The same stream was putting its nodes in place when it stopped.
  var resume = false
  /// This volume's snapshot taken once this stream was in (`done`).
  public internal(set) var snapshot: SnapshotRecord?
  /// Each node received: the sender's inode, this volume's, its names
  /// (the sender's directories) and its time.
  var placed: [(sent: UInt64, ino: UInt64, names: [(dir: UInt64, name: [UInt8])], mtime: UInt64)] = []
  var gone: [UInt64] = []
  /// The node whose names and attributes are coming, and the attributes
  /// that came.
  var node: (ino: UInt64, attributes: [[UInt8]])?
  /// The file being written, its size once its data is in.
  var current: (ino: UInt64, size: UInt64)?
  /// The directories whose entries this changed, with their times before
  /// (by inode): put back, but for those the stream sets.
  var times: [(dir: UInt64, mtime: UInt64)] = []
  /// Nodes the last `receive` changed: a page cache over them is stale.
  public internal(set) var touched: [UInt64] = []
  public internal(set) var records: UInt64 = 0

  static let stagingName = Array(".receiving".utf8)
}

extension FileSystem {
  /// A receiver of a stream into directory `dir`.
  public func receiver(into dir: UInt64) -> Receiver { Receiver(dir: dir) }

  /// Takes the next bytes of a stream, applying each record they complete.
  /// A record that fails stops the stream: what came before it is applied.
  /// An incremental stream is refused (`diverged`) where the directory no
  /// longer holds what the last one left. Once the end is in, this volume
  /// takes a snapshot (`Receiver.snapshot`).
  public mutating func receive(_ r: inout Receiver, _ bytes: [UInt8], now: UInt64) throws(TaisceError) {
    guard !r.done else { throw .invalid }
    r.touched = []
    r.buffer += bytes
    var at = 0
    while r.buffer.count - at >= 5 {
      guard !r.done else { throw .invalid }
      let kind = r.buffer[at]
      let length = Int(r.buffer.get(UInt32.self, at: at + 1))
      guard length <= SendRecord.limit(kind) else { throw .invalid }
      guard r.buffer.count - at - 5 >= length else { break }
      let payload = Array(r.buffer[(at + 5)..<(at + 5 + length)])
      at += 5 + length
      try apply(&r, kind, payload, now: now)
    }
    r.buffer.removeFirst(at)
  }

  mutating func apply(_ r: inout Receiver, _ kind: UInt8, _ payload: [UInt8], now: UInt64) throws(TaisceError) {
    var p = RecordReader(b: payload)
    guard r.started || kind == SendRecord.header else { throw .invalid }
    switch kind {
    case SendRecord.header:
      guard !r.started, try p.u32() == SendRecord.magic else { throw .invalid }
      let version = try p.u32()
      guard version == SendRecord.version else { throw .unsupportedVersion(version) }
      r.uuid = try p.take(16)
      r.from = try p.u64()
      r.to = try p.u64()
      try startReceiving(&r, now: now)
      r.started = true
    case SendRecord.node:
      try finishNode(&r, now: now)
      try finishFile(&r, now: now)
      try receiveNode(&r, &p, now: now)
      r.records += 1
    case SendRecord.name:
      guard r.node != nil else { throw .invalid }
      let dir = try p.u64()
      r.placed[r.placed.count - 1].names.append((dir, try p.name()))
    case SendRecord.attribute:
      guard let node = r.node else { throw .invalid }
      let name = try FSKey.attributeName(try p.name())
      guard !SendRecord.isOurs(name), let kind = AttributeKind(rawValue: try p.u8()) else { throw .invalid }
      let value = try AttributeValue.decode(kind, Array(payload[p.at...]))
      if try attribute(node.ino, name) != value { try setAttribute(node.ino, name, value, now: now) }
      r.node!.attributes.append(name)
    case SendRecord.data:
      try finishNode(&r, now: now)
      let ino = try p.u64(), offset = try p.u64()
      guard let c = r.current, ino == r.placed.last?.sent else { throw .invalid }
      try write(c.ino, offset: offset, Array(payload[p.at...]), now: now)
    case SendRecord.gone:
      try finishNode(&r, now: now)
      try finishFile(&r, now: now)
      let sent = try p.u64()
      // What goes must be as it was left: else changes made here would go.
      if sent != Self.root, let ino = try received(r, sent), !r.resume, try !isStaged(r, ino),
        try !unchanged(r, ino)
      {
        throw .diverged
      }
      r.gone.append(sent)
      r.records += 1
    case SendRecord.end:
      try finishNode(&r, now: now)
      try finishFile(&r, now: now)
      guard try p.u64() == r.records else { throw .invalid }
      try finishReceiving(&r, now: now)
    default:
      throw .invalid
    }
  }

  /// The directory's base must be what the stream builds on: none for
  /// everything, else the sender's and the snapshot sent from, and this
  /// volume's snapshot of what that left. What a stream that stopped left
  /// in the staging directory is put back to that.
  mutating func startReceiving(_ r: inout Receiver, now: UInt64) throws(TaisceError) {
    let sender = try attribute(r.dir, SendRecord.sentFrom)
    let held = try attribute(r.dir, SendRecord.sentTxg)
    if let mark = try attribute(r.dir, SendRecord.sentFinishing) {
      guard case .bytes(let m) = mark, m.count == 32 else { throw .diverged }
      if held == .uint64(FSKey.readU64(m, at: 24)) {
        _ = try removeAnyAttribute(r.dir, SendRecord.sentFinishing, now: now)  // it did finish
      } else {
        guard m == Self.finishingMark(r) else { throw .diverged }
        r.resume = true
      }
    }
    if r.from == 0 {
      guard sender == nil else { throw .exists }
    } else {
      guard sender == .bytes(r.uuid), held == .uint64(r.from) else { throw .invalid }
      guard case .uint64(let txg)? = try attribute(r.dir, SendRecord.sentBase),
        let base = try snapshots().first(where: { $0.txg == txg })
      else { throw .diverged }
      r.base = base
      r.baseTrees = try engine.snapshotTrees(base)
      r.lease = hold(from: nil, to: base.txg)
    }
    if let index = indices.first(where: { $0.name == SendRecord.sentIno }) {
      guard index.kind == .bytes else { throw .invalid }
    } else {
      try declareAnyIndex(SendRecord.sentIno, .bytes)
    }
    while try !backfill(budget: 4096) {}
    do throws(TaisceError) {
      r.staging = try lookup(r.dir, Receiver.stagingName)
    } catch .notFound {
      r.staging = try create(r.dir, Receiver.stagingName, .directory, mode: 0o700, now: now)
    }
    if r.base != nil {
      for e in try list(r.staging) { try restore(&r, e.entry.ino, now: now) }
    }
  }

  /// Keeps `from` and `to` from deletion while the lease lives.
  mutating func hold(from: UInt64?, to: UInt64) -> SendLease {
    let hold = SendHold(from: from, to: to)
    sendHolds.removeAll { $0.released.load(ordering: .acquiring) }
    sendHolds.append(hold)
    return SendLease(hold)
  }

  static func finishingMark(_ r: Receiver) -> [UInt8] { r.uuid + FSKey.u64(r.from) + FSKey.u64(r.to) }

  /// `ino`'s inode as a snapshot's trees have it, or nil.
  mutating func inode(_ ino: UInt64, in trees: [(id: UInt64, tree: BTree, changed: Bool)]) throws(TaisceError) -> Inode? {
    try withTrees(trees) { (v: inout Self) throws(TaisceError) in
      do throws(TaisceError) { return try v.stat(ino) } catch .notFound { return nil }
    }
  }

  /// Gives `ino` the data, mode, time and attributes it has in the base
  /// snapshot (nothing if it isn't there): a stream that stopped may have
  /// changed them, and the next sends only what differs from what the
  /// snapshot holds.
  mutating func restore(_ r: inout Receiver, _ ino: UInt64, now: UInt64) throws(TaisceError) {
    let base = r.baseTrees
    guard let then = try inode(ino, in: base) else { return }
    r.touched.append(ino)
    let bs = UInt64(Self.blockSize)
    if then.type == .file {
      let have = try Self.blockSums(&self, ino)
      let had = try withTrees(base) { (v: inout Self) throws(TaisceError) in try Self.blockSums(&v, ino) }
      for block in Self.differing(had, have, below: Self.blockCount(then.size)) {
        let bytes = try withTrees(base) { (v: inout Self) throws(TaisceError) in
          try v.read(ino, offset: block * bs, count: Self.blockSize)
        }
        try write(ino, offset: block * bs, bytes, now: now)
      }
      try truncate(ino, size: then.size, now: now)
    }
    var kept: [(name: [UInt8], value: AttributeValue)] = []
    try withTrees(base) { (v: inout Self) throws(TaisceError) in
      for a in try v.attributes(ino) where !SendRecord.isOurs(a.name) {
        if let value = try v.attribute(ino, a.name) { kept.append((a.name, value)) }
      }
    }
    for a in try attributes(ino) where !SendRecord.isOurs(a.name) && !kept.contains(where: { $0.name == a.name }) {
      _ = try removeAttribute(ino, a.name, now: now)
    }
    for (name, value) in kept where try attribute(ino, name) != value {
      try setAttribute(ino, name, value, now: now)
    }
    if then.type != .symlink { try setAttributes(ino, mode: then.mode, mtime: then.mtime, now: now) }
  }

  /// This volume's node for the sender's `sent` in this receive directory,
  /// if it has one with a name.
  mutating func received(_ r: Receiver, _ sent: UInt64) throws(TaisceError) -> UInt64? {
    if sent == Self.root { return r.dir }
    for ino in try indexLookup(SendRecord.sentIno, equal: .bytes(Self.sentKey(r, sent))) {
      if try stat(ino).links > 0 { return ino }  // not one on its way out, still open
    }
    return nil
  }

  static func sentKey(_ r: Receiver, _ sent: UInt64) -> [UInt8] { FSKey.u64(r.dir) + r.uuid + FSKey.u64(sent) }

  /// Whether `ino` waits in the staging directory.
  mutating func isStaged(_ r: Receiver, _ ino: UInt64) throws(TaisceError) -> Bool {
    let staging = r.staging
    return try names(ino).contains { $0.dir == staging }
  }

  /// Whether `ino` is as the last stream left it: its inode as the base
  /// snapshot has it (a directory's kind, permissions, owners and parent:
  /// its entries and times change as others do), and still in the directory
  /// received into.
  mutating func unchanged(_ r: Receiver, _ ino: UInt64) throws(TaisceError) -> Bool {
    guard r.base != nil, let then = try inode(ino, in: r.baseTrees) else { return false }
    let live = try stat(ino)
    if live.type == .directory {
      guard then.type == .directory, live.mode == then.mode, live.uid == then.uid, live.gid == then.gid,
        live.parent == then.parent
      else { return false }
    } else {
      guard live == then else { return false }
    }
    for (dir, _) in try names(ino) {
      var at = dir
      var depth = 0
      while at != r.dir {
        let up = try stat(at).parent
        guard up != at, depth < 4096 else { return false }
        at = up
        depth += 1
      }
    }
    return true
  }

  /// A staging name: the sender's inode in hex.
  static func stagingName(_ sent: UInt64) -> [UInt8] {
    let digits = Array("0123456789abcdef".utf8)
    return (0..<16).map { digits[Int((sent >> (60 - 4 * UInt64($0))) & 0xF)] }
  }

  /// Where `key` is, or belongs, in `list`, sorted.
  static func position(_ count: Int, _ key: UInt64, _ at: (Int) -> UInt64) -> Int {
    var lo = 0, hi = count
    while lo < hi {
      let mid = (lo + hi) / 2
      if at(mid) < key { lo = mid + 1 } else { hi = mid }
    }
    return lo
  }

  /// Keeps `dir`'s time before its entries change.
  mutating func remember(_ r: inout Receiver, _ dir: UInt64) throws(TaisceError) {
    guard dir != r.staging else { return }
    let i = Self.position(r.times.count, dir) { r.times[$0].dir }
    guard i == r.times.count || r.times[i].dir != dir else { return }
    r.times.insert((dir, try stat(dir).mtime), at: i)
  }

  /// Moves a node's names into the staging directory: one there, by its
  /// sender's inode, the rest unlinked.
  mutating func stage(_ r: inout Receiver, _ ino: UInt64, _ sent: UInt64, now: UInt64) throws(TaisceError) {
    let names = try self.names(ino)
    let here = Self.stagingName(sent)
    var kept = names.contains { $0.dir == r.staging && $0.name == here }
    for (dir, name) in names where !(dir == r.staging && name == here) {
      try remember(&r, dir)
      if kept {
        try unlink(dir, name, now: now)
      } else {
        try rename(dir, name, r.staging, here, now: now)
        kept = true
      }
    }
  }

  mutating func receiveNode(_ r: inout Receiver, _ p: inout RecordReader, now: UInt64) throws(TaisceError) {
    let sent = try p.u64()
    guard let type = NodeType(rawValue: try p.u8()) else { throw .invalid }
    let inFrom = try p.u8() != 0 && r.from != 0
    let mode = try p.u32(), mtime = try p.u64(), size = try p.u64()
    let target = try p.bytes()
    guard sent != Self.root || type == .directory else { throw .invalid }
    var ino = try received(r, sent)
    if inFrom && sent != Self.root {
      // Only what differs is sent: what's here must be the rest.
      guard let have = ino else { throw .diverged }
      if !r.resume, try !isStaged(r, have), try !unchanged(r, have) { throw .diverged }
    }
    if let have = ino, sent != Self.root {
      // Another kind now, or a link to elsewhere: made again.
      let n = try stat(have)
      let relink = n.type == .symlink ? try readlink(have) != target : false
      try stage(&r, have, sent, now: now)
      if n.type != type || relink {
        try remove(r.staging, Self.stagingName(sent), type: n.type, now: now)
        ino = nil
      } else if type == .file && !inFrom {
        // All of it is coming: what a stream that stopped wrote goes, holes too.
        try truncate(have, size: 0, now: now)
      }
    }
    if ino == nil {
      let here = Self.stagingName(sent)
      let made = type == .symlink
        ? try symlink(r.staging, here, target: target, now: now)
        : try create(r.staging, here, type, mode: mode, now: now)
      try setAnyAttribute(made, SendRecord.sentIno, .bytes(Self.sentKey(r, sent)), now: now)
      ino = made
    }
    let local = ino!
    if type != .symlink { try setAttributes(local, mode: mode, now: now) }
    r.placed.append((sent, local, [], mtime))
    r.node = (local, [])
    r.touched.append(local)
    if type == .file { r.current = (local, size) }
  }

  /// The current node's names and attributes are all in: the attributes not
  /// sent go.
  mutating func finishNode(_ r: inout Receiver, now: UInt64) throws(TaisceError) {
    guard let node = r.node, let p = r.placed.last else { return }
    r.node = nil
    guard p.sent == Self.root || !p.names.isEmpty else { throw .invalid }
    for a in try attributes(node.ino) where !SendRecord.isOurs(a.name) && !node.attributes.contains(a.name) {
      _ = try removeAttribute(node.ino, a.name, now: now)
    }
  }

  /// The current file's data is all in: it takes its size.
  mutating func finishFile(_ r: inout Receiver, now: UInt64) throws(TaisceError) {
    guard let c = r.current else { return }
    r.current = nil
    if try stat(c.ino).size != c.size { try truncate(c.ino, size: c.size, now: now) }
  }

  /// Removes `name` in `dir`, a `type`.
  mutating func remove(_ dir: UInt64, _ name: [UInt8], type: NodeType, now: UInt64) throws(TaisceError) {
    if type == .directory { try rmdir(dir, name, now: now) } else { try unlink(dir, name, now: now) }
  }

  /// What's still staged once the stream's nodes are placed is what a
  /// stream that stopped left: it goes back where the base snapshot has it,
  /// or, made by that stream, goes.
  mutating func unstage(_ r: inout Receiver, now: UInt64) throws(TaisceError) {
    while true {
      let left = try list(r.staging).map { $0.entry }
      if left.isEmpty { return }
      for e in left {
        var names: [(dir: UInt64, name: [UInt8])] = []
        var then: Inode? = nil
        if r.base != nil, let found = try inode(e.ino, in: r.baseTrees) {
          then = found
          names = try withTrees(r.baseTrees) { (v: inout Self) throws(TaisceError) in try v.names(e.ino) }
        }
        if let then, !names.isEmpty {
          for (i, (dir, name)) in names.enumerated() {
            // Its place taken, or gone: not what the last stream left.
            do throws(TaisceError) {
              _ = try lookup(dir, name)
              throw TaisceError.diverged
            } catch .notFound {}
            try remember(&r, dir)
            if i == 0 {
              try rename(r.staging, e.name, dir, name, now: now)
            } else {
              try link(e.ino, dir, name, now: now)
            }
          }
          if then.type != .symlink { try setAttributes(e.ino, mtime: then.mtime, now: now) }
        } else {
          if e.type == .directory {
            // What's in it is dealt with in the next round.
            for c in try list(e.ino).map({ $0.entry }) {
              try rename(e.ino, c.name, r.staging, [0x78] + Self.stagingName(c.ino), now: now)
            }
          }
          try remove(r.staging, e.name, type: e.type, now: now)
        }
      }
    }
  }

  /// The end: what's gone goes, every node received takes its names, this
  /// volume takes a snapshot, and the directory records what it now holds.
  mutating func finishReceiving(_ r: inout Receiver, now: UInt64) throws(TaisceError) {
    try setAnyAttribute(r.dir, SendRecord.sentFinishing, .bytes(Self.finishingMark(r)), now: now)
    // Gone nodes to the staging directory, then out: its directories are
    // empty by now, their children staged or gone themselves.
    var going: [(ino: UInt64, sent: UInt64, type: NodeType)] = []
    for sent in r.gone {
      guard let ino = try received(r, sent), ino != r.dir else { continue }
      try stage(&r, ino, sent, now: now)
      going.append((ino, sent, try stat(ino).type))
    }
    for g in going where g.type != .directory { try unlink(r.staging, Self.stagingName(g.sent), now: now) }
    for g in going where g.type == .directory { try rmdir(r.staging, Self.stagingName(g.sent), now: now) }
    // Every node to its names: the first by rename, the others links.
    for p in r.placed where p.sent != Self.root {
      for (i, (sentDir, name)) in p.names.enumerated() {
        guard let dir = try received(r, sentDir) else { throw .diverged }
        try remember(&r, dir)
        if i == 0 {
          try rename(r.staging, Self.stagingName(p.sent), dir, name, now: now)
        } else {
          try link(p.ino, dir, name, now: now)
        }
      }
    }
    try unstage(&r, now: now)
    try rmdir(r.dir, Receiver.stagingName, now: now)
    // Those still here (a directory gone with its children was touched).
    var changed = r.placed.map { $0.ino } + going.map { $0.ino }
    changed.sort()
    for t in r.times {
      let i = Self.position(changed.count, t.dir) { changed[$0] }
      if i < changed.count && changed[i] == t.dir { continue }
      do throws(TaisceError) {
        try setAttributes(t.dir, mtime: t.mtime, now: now)
      } catch .notFound {}  // one a stream that stopped made
    }
    for p in r.placed { try setAttributes(p.ino, mtime: p.mtime, now: now) }
    // The snapshot first: the directory only says it holds the stream once
    // there is one to compare the next with.
    let snapshot = try takeSnapshot(now: now)
    r.snapshot = snapshot
    r.lease = nil
    try setAnyAttribute(r.dir, SendRecord.sentFrom, .bytes(r.uuid), now: now)
    try setAnyAttribute(r.dir, SendRecord.sentBase, .uint64(snapshot.txg), now: now)
    try setAnyAttribute(r.dir, SendRecord.sentTxg, .uint64(r.to), now: now)
    _ = try removeAnyAttribute(r.dir, SendRecord.sentFinishing, now: now)
    r.done = true
  }
}
