// [BM] Bulk reads and writes of a node (design 02, D103): a queue pair of the one ring (lib/ring), the SQ going to the server and the CQ
// coming back, in two Memories split by who writes them. The client's holds the SQ's tail and slots, the CQ's head and the area where the bytes
// of a write wait; the server's holds the CQ's tail and slots, the SQ's head and the area where the bytes of a read are put. Each side maps its
// own read-write and its peer's read-only, and each sleeps on a Counter its peer adds to when a cursor crosses the sleeper's threshold (R.6).
// An SQ entry asks for a read or write of a range of the node and names a range of the data area it moves from or to; its CQ entry says how it
// went. Control stays on calls: `attach` is one (a half each way), and the ring carries file data only.
//
//     var file = try root.open("data/big")
//     var bulk = try NodeBulkChannel(file)
//     let bytes = try bulk.read(at: 0, count: 1 << 20)
//
// R.4 asks for sealed memory; the kernel has no `mem_seal` yet, so each region is made eager and a peer's is checked (not resizable, not paged,
// as large as it says) before it is mapped.

import AthRing
import IPC

typealias NativeProducer = RingProducer<NativeMemory, Sound>
typealias NativeConsumer = RingConsumer<NativeMemory, Sound>

/// The layout both sides agree on.
public enum NodeBulk {
  /// An SQ entry: operation (u32) and 4 reserved bytes, tag, the node's offset, the length, the data area's offset (u64 each).
  public static let sqEntry = 40
  /// A CQ entry: tag (u64), status (i32: 0, or a NodeError's code), bytes moved (u32).
  public static let cqEntry = 16
  /// The rings' formats (`format` in the header): "NBSQ" and "NBCQ", version 1.
  public static let sqFormat: UInt64 = 0x1_5153_424E
  public static let cqFormat: UInt64 = 0x1_5143_424E
  public static let read: UInt32 = 1
  public static let write: UInt32 = 2
  static let page = 4096
  /// The most data area a side may ask for (a server makes its own as large, eagerly), and the most entries.
  static let maxData = 4 << 20
  static let maxSlots = 256

  /// Where a region's data area begins: after the ring's slots, at a page. Nil for a ring that can't be.
  static func dataOffset(slotSize: Int, slots: Int) -> Int? {
    guard slots <= maxSlots, let ring = Layout.size(slotSize: slotSize, count: slots) else { return nil }
    return (ring + page - 1) & ~(page - 1)
  }

  /// The peer's half, checked and mapped read-only: its region is plain memory (not resizable, not paged) as large as the half says, the
  /// half names a ring that fits and a data area after it. The mapping, its size in bytes.
  static func mapPeer(_ bulk: borrowing NodeIPC.Bulk, slotSize: Int) -> PeerMap? {
    let slots = Int(bulk.slots)
    guard let first = dataOffset(slotSize: slotSize, slots: slots), bulk.dataOffset == UInt64(first), bulk.dataSize <= UInt64(maxData)
    else { return nil }
    let bytes = first + Int(bulk.dataSize)
    guard let info = try? Sys.Memory.info(bulk.region), !info.resizable, !info.paged, info.pages >= UInt64((bytes + page - 1) / page),
      let mapping = try? Mapping(bulk.region, length: UInt64(bytes), writable: false)
    else { return nil }
    return PeerMap(mapping: mapping, bytes: bytes)
  }
}

/// A peer's region, mapped.
struct PeerMap: ~Copyable {
  let mapping: Mapping
  let bytes: Int
}

/// One side's memory and the rings in it, as both sides make them: `slotSize` the entries of the ring this side produces, `slots` its count.
struct BulkRegion: ~Copyable {
  let memory: Handle
  let mapping: Mapping
  let bytes: Int
  let dataOffset: Int
  let dataSize: Int

  /// A region of `slots` entries of `slotSize` and `dataSize` bytes of data after them, formatted for the ring it produces (`format`) and for
  /// the one it consumes.
  init?(slots: Int, slotSize: Int, dataSize: Int, format: UInt64) {
    guard dataSize >= 0, dataSize <= NodeBulk.maxData, let first = NodeBulk.dataOffset(slotSize: slotSize, slots: slots),
      let ring = Layout.size(slotSize: slotSize, count: slots)
    else { return nil }
    let bytes = first + dataSize
    guard let memory = try? Sys.Memory.create(pages: UInt64((bytes + NodeBulk.page - 1) / NodeBulk.page), eager: true),
      let mapping = try? Mapping(memory, length: UInt64(bytes))
    else { return nil }
    let base = unsafe mapping.address
    guard unsafe NativeProducer.format(base, size: ring, slotSize: slotSize, count: slots, format: format),
      unsafe NativeConsumer.format(base, size: ring)
    else { return nil }
    self.memory = memory
    self.mapping = mapping
    self.bytes = bytes
    dataOffset = first
    self.dataSize = dataSize
  }

  var base: UnsafeMutableRawPointer { unsafe mapping.address }
  var data: UnsafeMutableRawPointer { unsafe mapping.address + dataOffset }

  /// This region as the half to send: a copy the peer may map for reading, and the Counter it adds to.
  func half(slots: Int, bell: borrowing Counter) -> NodeIPC.Bulk? {
    guard let copy = try? memory.copy(Rights.mapRead | Rights.inspect | Rights.grant), let pair = try? bell.duplicate() else { return nil }
    var m: Handle?, s: Handle?
    pair.take(memory: &m, signal: &s)
    guard let m, let s else { return nil }
    return NodeIPC.Bulk(region: copy, bellMemory: m, bellSignal: s, slots: UInt32(slots), dataOffset: UInt64(dataOffset), dataSize: UInt64(dataSize))
  }
}

/// The Counter a peer's half carries.
func counter(of bulk: consuming NodeIPC.Bulk) -> Counter? {
  let m = bulk.bellMemory, s = bulk.bellSignal
  return try? Counter(memory: m, signal: s)
}

// MARK: The server's side

/// A queue pair attached to a session's node, served on a thread of its own: it sleeps on its Counter until the client adds to it (the client
/// does when a cursor crosses the threshold the server set), takes the SQ's entries, and answers each in the CQ. `io` reads or writes the node:
/// the bytes moved, or its error; for a write the buffer is the client's, mapped read-only. Entries are done in the order they come, and each
/// completion says which entry it ends. `close` ends the thread.
public final class NodeBulkServer: @unchecked Sendable {
  public typealias IO = (_ op: UInt32, _ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) throws(NodeIPC.NodeError) -> UInt32
  /// What a server whose node can have several in hand does with the entries found ready together (checked, in the order they came): one
  /// result for each, a status (0, or a NodeError's code) and the bytes moved. The writes among them are done in order.
  public typealias Batch = (_ entries: [(op: UInt32, offset: UInt64, buffer: UnsafeMutableRawBufferPointer)]) -> [(status: Int32, count: UInt32)]

  let region: BulkRegion
  let peer: Mapping
  var sq: NativeConsumer
  var cq: NativeProducer
  let bell: Counter
  let peerBell: Counter
  let io: IO
  let batch: Batch?
  let slots: Int
  let readArea: UnsafeMutableRawPointer
  let writeArea: UnsafeRawPointer
  let areaSize: Int
  let lock = Lock()
  var closed = false
  var running = false
  /// What the thread has done: entries answered, and the most it found ready in one pass.
  public private(set) var served = 0
  public private(set) var peakReady = 0
  var reply: NodeIPC.Bulk?

  /// Takes the client's half and makes the server's. Nil if the client's doesn't hold together (`invalid`). With `batch`, the entries found
  /// ready at once go to it together (a node that serves reads in flight together); else each goes to `io`, one after another.
  public init?(_ client: consuming NodeIPC.Bulk, io: @escaping IO, batch: Batch? = nil) {
    let slots = Int(client.slots)
    let dataSize = Int(truncatingIfNeeded: client.dataSize)
    guard let peer = NodeBulk.mapPeer(client, slotSize: NodeBulk.sqEntry),
      let region = BulkRegion(slots: slots, slotSize: NodeBulk.cqEntry, dataSize: dataSize, format: NodeBulk.cqFormat),
      let theirData = NodeBulk.dataOffset(slotSize: NodeBulk.sqEntry, slots: slots),
      let peerBell = counter(of: client), let bell = try? Counter.create(), let half = region.half(slots: slots, bell: bell)
    else { return nil }
    let me = region.base, you = unsafe peer.mapping.address
    guard let sq = unsafe NativeConsumer(producerRegion: you, producerSize: peer.bytes, consumerRegion: me, consumerSize: region.bytes,
                                         slotSize: NodeBulk.sqEntry, format: NodeBulk.sqFormat),
      let cq = unsafe NativeProducer(producerRegion: me, producerSize: region.bytes, consumerRegion: you, consumerSize: peer.bytes,
                                     slotSize: NodeBulk.cqEntry, format: NodeBulk.cqFormat)
    else { return nil }
    unsafe readArea = region.data
    unsafe writeArea = UnsafeRawPointer(you + theirData)
    self.region = region
    self.peer = peer.mapping
    self.sq = sq
    self.cq = cq
    self.bell = bell
    self.peerBell = peerBell
    self.slots = slots
    areaSize = dataSize
    unsafe self.io = io
    unsafe self.batch = batch
    reply = consume half
  }

  /// The half to answer the attach with (once).
  public func takeReply() -> NodeIPC.Bulk? { reply.take() }

  /// Starts the thread.
  public func start() throws(Status) {
    lock.lock()
    running = true
    lock.unlock()
    do throws(Status) {
      let thread = try Thread.spawn { [self] in
        run()
        lock.withLock { running = false }
      }
      _ = thread.release()
    } catch {
      lock.withLock { running = false }
      throw error
    }
  }

  /// Whether the thread is still serving.
  public var isRunning: Bool { lock.withLock { running } }

  /// Ends the thread (it finishes the entry it is on).
  public func close() {
    lock.withLock { closed = true }
    try? bell.add(1)
  }

  var isClosed: Bool { lock.withLock { closed } }

  func run() {
    let size = NodeBulk.sqEntry
    var entry = [UInt8](repeating: 0, count: size)
    var out = [UInt8](repeating: 0, count: NodeBulk.cqEntry)
    while !isClosed {
      let n = Int(sq.ready())
      if sq.broken { return }  // R.8: the client's cursors are wrong
      if n == 0 {
        let seen = bell.read()
        switch sq.prepareWait(entries: 1) {
        case .go: continue
        case .sleep:
          try? bell.wait(until: seen + 1)
          sq.endWait()
        }
        continue
      }
      if n > peakReady { peakReady = n }
      // Each entry is copied out once and judged from the copy; a slot is free as soon as its copy is made, which the client may rely on.
      var entries = [UInt8](repeating: 0, count: n * size)
      for i in 0..<n {
        unsafe entries.withUnsafeMutableBytes { unsafe sq.get(UInt64(i), to: $0.baseAddress! + i * size) }
      }
      if sq.release(UInt64(n)) { try? peerBell.add(1) }
      func emit(_ tag: UInt64, _ status: Int32, _ count: UInt32) -> Bool {
        guard reserve() else { return false }
        unsafe out.withUnsafeMutableBytes { slot in
          unsafe slot.storeBytes(of: tag.littleEndian, as: UInt64.self)
          unsafe slot.storeBytes(of: status.littleEndian, toByteOffset: 8, as: Int32.self)
          unsafe slot.storeBytes(of: count.littleEndian, toByteOffset: 12, as: UInt32.self)
          unsafe cq.put(0, from: slot.baseAddress!)
        }
        if cq.publish(1) { try? peerBell.add(1) }
        served += 1
        return true
      }
      if let batch {
        var answers: [(UInt64, Int32, UInt32)] = []
        var checked: [(op: UInt32, offset: UInt64, buffer: UnsafeMutableRawBufferPointer)] = []
        var at: [Int] = []
        for i in 0..<n {
          for j in 0..<size { entry[j] = entries[i * size + j] }
          let (tag, e, ok) = check(entry)
          answers.append((tag, e, 0))
          if let ok { checked.append(ok); at.append(i) }
        }
        let results = batch(checked)
        for k in 0..<at.count {
          if k < results.count { answers[at[k]].1 = results[k].status; answers[at[k]].2 = results[k].count } else { answers[at[k]].1 = NodeIPC.NodeError.io.rawValue }
        }
        for (tag, status, count) in answers { guard emit(tag, status, count) else { return } }
      } else {
        for i in 0..<n {
          for j in 0..<size { entry[j] = entries[i * size + j] }
          let (tag, status, count) = handle(entry)
          guard emit(tag, status, count) else { return }
        }
      }
    }
  }

  /// Waits for a free CQ slot, which a client that keeps its entries within the CQ's count never makes it do. False if the thread is to end.
  func reserve() -> Bool {
    while cq.space() == 0 {
      if cq.broken || isClosed { return false }
      let seen = bell.read()
      switch cq.prepareWait(slots: 1) {
      case .go: continue
      case .sleep:
        try? bell.wait(until: seen + 1)
        cq.endWait()
      }
    }
    return true
  }

  /// One SQ entry, checked against the data area: its tag, and the operation to do (nil: the status to answer with, `invalid`).
  func check(_ e: [UInt8]) -> (UInt64, Int32, (op: UInt32, offset: UInt64, buffer: UnsafeMutableRawBufferPointer)?) {
    func u64(_ at: Int) -> UInt64 {
      var v: UInt64 = 0
      for i in 0..<8 { v |= UInt64(e[at + i]) << (8 * UInt64(i)) }
      return v
    }
    let op = UInt32(truncatingIfNeeded: u64(0)), tag = u64(8), offset = u64(16), length = u64(24), at = u64(32)
    guard op == NodeBulk.read || op == NodeBulk.write, length <= UInt64(areaSize), at <= UInt64(areaSize) - length else {
      return (tag, NodeIPC.NodeError.invalid.rawValue, nil)
    }
    let start = unsafe op == NodeBulk.read ? readArea + Int(at) : UnsafeMutableRawPointer(mutating: writeArea) + Int(at)
    return (tag, 0, (op, offset, unsafe UnsafeMutableRawBufferPointer(start: start, count: Int(length))))
  }

  /// One SQ entry, done with `io`: its tag, status and bytes moved.
  func handle(_ e: [UInt8]) -> (UInt64, Int32, UInt32) {
    let (tag, status, checked) = check(e)
    guard let (op, offset, buffer) = checked else { return (tag, status, 0) }
    do throws(NodeIPC.NodeError) {
      return (tag, 0, try unsafe io(op, offset, buffer))
    } catch {
      return (tag, error.rawValue, 0)
    }
  }
}

// MARK: The client's side

/// A client's queue pair on a node: reads and writes of any size, split into entries of a chunk each (the data area over the slots), up to a
/// slot's worth in flight at once.
@safe public struct NodeBulkChannel: ~Copyable {
  public typealias Failure = IPCError<NodeIPC.NodeError>

  /// The node's client, if the pair holds it (nil: the caller's, D103).
  var node: NodeIPC.NodeClient?
  let region: BulkRegion
  let peer: Mapping
  var sq: NativeProducer
  var cq: NativeConsumer
  let bell: Counter
  let peerBell: Counter
  let writeArea: UnsafeMutableRawPointer
  let readArea: UnsafeRawPointer
  let slots: Int
  public let chunk: Int
  var nextTag: UInt64 = 1
  /// How long a wait for completions may take, in ns; Int64.max: no limit.
  public var timeout: Int64 = 10_000_000_000
  /// Entries asked for and not yet taken back, by tag; completions taken from the CQ and not yet matched to their entry.
  var pending: [UInt64] = []
  var done: [(tag: UInt64, status: Int32, count: UInt32)] = []
  /// Entries in flight now, and the most there have been at once (a mechanism's count: that reads went ahead).
  public private(set) var inFlight = 0
  public private(set) var peakInFlight = 0
  /// A file's reads asked for ahead (`readAhead`, File.swift), in order: each its tag, chunk, offset, length and, once done, the bytes it
  /// moved; how much of the first has been given; and its writes behind (`writeBehind`), each its tag, chunk and length. The first failure of
  /// a write behind waits for the next call to say it.
  var ahead: [(tag: UInt64, chunk: Int, offset: UInt64, length: Int, done: UInt32?, failed: NodeIPC.NodeError?)] = []
  var aheadUsed = 0
  var behind: [(tag: UInt64, chunk: Int, length: Int)] = []
  var behindFailure: NodeIPC.NodeError?

  /// Makes a queue pair of `slots` (a power of 2) and a data area each way of `dataSize` bytes, and attaches it to `node`'s node.
  public init(_ node: consuming NodeIPC.NodeClient, slots: Int = 16, dataSize: Int = 512 * 1024) throws(Failure) {
    var node = node
    try self.init(attachingTo: &node, slots: slots, dataSize: dataSize)
    self.node = consume node
  }

  /// The same, attached to `node`'s node, which stays the caller's and must outlive the pair: a file's messages and its ring on one channel
  /// (NodeFile, D103).
  public init(attachingTo node: inout NodeIPC.NodeClient, slots: Int = 16, dataSize: Int = 512 * 1024) throws(Failure) {
    guard dataSize >= slots, slots > 0, dataSize % slots == 0,
      let region = BulkRegion(slots: slots, slotSize: NodeBulk.sqEntry, dataSize: dataSize, format: NodeBulk.sqFormat)
    else { throw .transport(.invalid) }
    guard let bell = try? Counter.create(), let half = region.half(slots: slots, bell: bell) else { throw .transport(.noMemory) }
    let answer = try node.attach(half)
    guard answer.slots == UInt32(slots), answer.dataSize == UInt64(dataSize), let peer = NodeBulk.mapPeer(answer, slotSize: NodeBulk.cqEntry),
      let theirData = NodeBulk.dataOffset(slotSize: NodeBulk.cqEntry, slots: slots), let peerBell = counter(of: answer)
    else { throw .wire(.invalidValue) }
    let me = region.base, you = unsafe peer.mapping.address
    guard let sq = unsafe NativeProducer(producerRegion: me, producerSize: region.bytes, consumerRegion: you, consumerSize: peer.bytes,
                                         slotSize: NodeBulk.sqEntry, format: NodeBulk.sqFormat),
      let cq = unsafe NativeConsumer(producerRegion: you, producerSize: peer.bytes, consumerRegion: me, consumerSize: region.bytes,
                                     slotSize: NodeBulk.cqEntry, format: NodeBulk.cqFormat)
    else { throw .wire(.invalidValue) }
    unsafe writeArea = region.data
    unsafe readArea = UnsafeRawPointer(you + theirData)
    self.node = nil
    self.region = region
    self.peer = peer.mapping
    self.sq = sq
    self.cq = cq
    self.bell = bell
    self.peerBell = peerBell
    self.slots = slots
    chunk = dataSize / slots
  }

  /// The most entries there have been in flight at once.
  public mutating func peak() -> Int { peakInFlight }

  /// One entry exactly as given, unchecked on this side, and its completion's error (nil: it went): for what a server does with an entry
  /// that names too much, or an operation it doesn't know.
  public mutating func askRaw(op: UInt32, offset: UInt64, length: Int, at: Int) throws(Failure) -> NodeIPC.NodeError? {
    let tag = submit([Entry(op: op, offset: offset, length: length, at: at)])[0]
    while true {
      if let d = takeDone(tag) { return d.status == 0 ? nil : NodeIPC.NodeError(rawValue: d.status) ?? .io }
      try reap(wait: true)
    }
  }

  /// Reads `count` bytes from `offset`: fewer at the end of the node.
  public mutating func read(at offset: UInt64, count: Int) throws(Failure) -> [UInt8] {
    var out: [UInt8] = []
    while out.count < count {
      let wave = submitWave(NodeBulk.read, at: offset + UInt64(out.count), remaining: count - out.count)
      let moved = try complete(wave)
      for (i, (length, got)) in zip(wave.indices, moved) {
        unsafe out.append(contentsOf: UnsafeRawBufferPointer(start: readArea + i * chunk, count: Int(got)))
        if Int(got) < length { return out }  // the end of the node
      }
    }
    return out
  }

  /// Writes `bytes` at `offset`, waiting for all of them; how many went.
  @discardableResult
  public mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(Failure) -> Int {
    var sent = 0
    while sent < bytes.count {
      let n = Swift.min(slots, (bytes.count - sent + chunk - 1) / chunk)
      for i in 0..<n {
        let from = sent + i * chunk, length = Swift.min(chunk, bytes.count - from)
        unsafe bytes.withUnsafeBytes { unsafe (writeArea + i * chunk).copyMemory(from: $0.baseAddress! + from, byteCount: length) }
      }
      let wave = submitWave(NodeBulk.write, at: offset + UInt64(sent), remaining: bytes.count - sent)
      for (length, moved) in try complete(wave) {
        sent += Int(moved)
        if Int(moved) < length { return sent }
      }
    }
    return sent
  }

  /// One entry asked for: its operation, the node's offset, length, and the data area's offset.
  struct Entry {
    var op: UInt32
    var offset: UInt64
    var length: Int
    var at: Int
  }

  /// Puts `entries` (at most the SQ has room for) in the SQ with one publish, and rings the server if it sleeps. Their tags.
  mutating func submit(_ entries: [Entry]) -> [UInt64] {
    var tags: [UInt64] = []
    var slot = [UInt8](repeating: 0, count: NodeBulk.sqEntry)
    for (i, e) in entries.enumerated() {
      let tag = nextTag
      nextTag &+= 1
      unsafe slot.withUnsafeMutableBytes { s in
        unsafe s.storeBytes(of: UInt64(e.op).littleEndian, as: UInt64.self)
        unsafe s.storeBytes(of: tag.littleEndian, toByteOffset: 8, as: UInt64.self)
        unsafe s.storeBytes(of: e.offset.littleEndian, toByteOffset: 16, as: UInt64.self)
        unsafe s.storeBytes(of: UInt64(e.length).littleEndian, toByteOffset: 24, as: UInt64.self)
        unsafe s.storeBytes(of: UInt64(e.at).littleEndian, toByteOffset: 32, as: UInt64.self)
        unsafe sq.put(UInt64(i), from: s.baseAddress!)
      }
      tags.append(tag)
    }
    pending += tags
    inFlight += entries.count
    if inFlight > peakInFlight { peakInFlight = inFlight }
    if sq.publish(UInt64(entries.count)) { try? peerBell.add(1) }
    return tags
  }

  /// Puts up to a slot's worth of entries, a chunk each (entry i using chunk i). Their tags and lengths.
  mutating func submitWave(_ op: UInt32, at offset: UInt64, remaining: Int) -> [(tag: UInt64, length: Int)] {
    let n = Swift.min(slots, (remaining + chunk - 1) / chunk, Int(sq.space()))
    var entries: [Entry] = []
    for i in 0..<n {
      entries.append(Entry(op: op, offset: offset + UInt64(i * chunk), length: Swift.min(chunk, remaining - i * chunk), at: i * chunk))
    }
    let tags = submit(entries)
    var wave: [(tag: UInt64, length: Int)] = []
    for i in 0..<n { wave.append((tags[i], entries[i].length)) }
    return wave
  }

  /// Takes the completions there are into `done`; with `wait`, waits for one first.
  mutating func reap(wait: Bool) throws(Failure) {
    let now = Clock.monotonic()
    let deadline = timeout > Int64.max - now ? 0 : now + timeout
    while true {
      let ready = Int(cq.ready())
      if cq.broken { throw .wire(.invalidValue) }
      if ready == 0 {
        guard wait else { return }
        let seen = bell.read()
        switch cq.prepareWait(entries: 1) {
        case .go: continue
        case .sleep:
          do throws(Status) { try bell.wait(until: seen + 1, deadline: deadline) } catch {
            cq.endWait()
            throw .transport(error)
          }
          cq.endWait()
        }
        continue
      }
      var slot = [UInt8](repeating: 0, count: NodeBulk.cqEntry)
      var entries: [(tag: UInt64, status: Int32, count: UInt32)] = []
      for i in 0..<ready {
        unsafe slot.withUnsafeMutableBytes { s in
          unsafe cq.get(UInt64(i), to: s.baseAddress!)
          let tag = UInt64(littleEndian: unsafe s.loadUnaligned(as: UInt64.self))
          let status = Int32(littleEndian: unsafe s.loadUnaligned(fromByteOffset: 8, as: Int32.self))
          let count = UInt32(littleEndian: unsafe s.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
          entries.append((tag, status, count))
        }
      }
      if cq.release(UInt64(ready)) { try? peerBell.add(1) }
      // A server's answer is checked: its tag one of ours, asked for and not yet answered.
      for e in entries {
        guard let k = pending.firstIndex(of: e.tag) else { throw .wire(.invalidValue) }
        pending.remove(at: k)
        inFlight -= 1
        done.append(e)
      }
      return
    }
  }

  /// The completion of `tag`, taken out of `done`, if it has come.
  mutating func takeDone(_ tag: UInt64) -> (status: Int32, count: UInt32)? {
    guard let k = done.firstIndex(where: { $0.tag == tag }) else { return nil }
    let e = done.remove(at: k)
    return (e.status, e.count)
  }

  /// Waits for `wave`'s completions: each entry's length and bytes moved, in the wave's order. The first failure is thrown.
  mutating func complete(_ wave: [(tag: UInt64, length: Int)]) throws(Failure) -> [(Int, UInt32)] {
    var moved = [UInt32?](repeating: nil, count: wave.count)
    var left = wave.count
    var failure: NodeIPC.NodeError?
    while left > 0 {
      try reap(wait: true)
      for (k, w) in wave.enumerated() where moved[k] == nil {
        guard let d = takeDone(w.tag) else { continue }
        guard Int(d.count) <= w.length else { throw .wire(.invalidValue) }
        moved[k] = d.count
        left -= 1
        if d.status != 0, failure == nil { failure = NodeIPC.NodeError(rawValue: d.status) ?? .io }
      }
    }
    if let failure { throw .remote(failure) }
    return zip(wave, moved).map { ($0.length, $1!) }
  }
}

// MARK: The tree serves it

extension Tree {
  /// What a ring entry does at `node`: a read or write of up to a chunk, in pieces of `maxIO`, each under the tree's lock as a request is.
  func ringIO(node: UInt64) -> NodeBulkServer.IO {
    return { [self] op, offset, buffer throws(NodeIPC.NodeError) in
      var moved = 0
      while moved < buffer.count {
        let piece = Swift.min(NodeIPC.maxIO, buffer.count - moved)
        let result: (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64)
        enter()
        if op == NodeBulk.read {
          result = run([.read(offset: offset + UInt64(moved), max: UInt32(piece))], from: node)
        } else {
          let data = unsafe Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(buffer.baseAddress! + moved), count: piece))
          result = run([.write(offset: offset + UInt64(moved), data: data)], from: node)
        }
        leave()
        if let failure = result.failure { throw failure.error }
        switch result.results.first {
        case .data(let bytes)?:
          guard bytes.count <= piece else { throw .invalid }
          unsafe bytes.withUnsafeBytes { b in
            if b.count > 0 { unsafe (buffer.baseAddress! + moved).copyMemory(from: b.baseAddress!, byteCount: b.count) }
          }
          moved += bytes.count
          if bytes.count < piece { return UInt32(moved) }  // the end of the node
        case .wrote(let n)?:
          moved += Int(n)
          if Int(n) < piece { return UInt32(moved) }
        default: throw .invalid
        }
      }
      return UInt32(moved)
    }
  }

  /// Serves the queue pair `bulk` is half of for the channel `session` has on `node` (the `attach` of `TreeServer`): the server's half.
  func attachRing(_ bulk: consuming NodeIPC.Bulk, session: UInt64, node: UInt64) throws(NodeIPC.NodeError) -> NodeIPC.Bulk {
    enter()
    guard session != 0, node < UInt64(nodes.count) else { leave(); throw .invalid }
    let n = nodes[Int(node)]
    // A leaf with bytes at offsets: a file, text or device, or one a client made. A stream's reads wait for bytes and aren't at offsets, a
    // Memory leaf is read as memory.
    guard !n.gone, n.kind == .file, n.stream == nil, n.memory == nil else {
      let directory = n.kind == .directory
      leave()
      if directory { throw .isDirectory }
      throw .unsupported
    }
    leave()
    ringLock.lock()
    for r in rings where r.session == session { ringLock.unlock(); throw .exists }
    ringLock.unlock()
    guard let server = NodeBulkServer(bulk, io: ringIO(node: node)), let reply = server.takeReply() else { throw .invalid }
    ringLock.lock()
    rings.append((session, server))
    ringLock.unlock()
    do throws(Status) { try server.start() } catch {
      endRing(session: session)
      throw .io
    }
    return reply
  }

  /// The ring `session` attached ends: its thread is told to stop.
  func endRing(session: UInt64) {
    ringLock.lock()
    var found: NodeBulkServer?
    var i = 0
    while i < rings.count {
      if rings[i].session == session {
        found = rings[i].server
        rings.remove(at: i)
      } else {
        i += 1
      }
    }
    if let s = found {
      ringsServed += s.served
      if s.peakReady > ringsPeakReady { ringsPeakReady = s.peakReady }
      retired.removeAll { !$0.isRunning }
      retired.append(s)
    }
    ringLock.unlock()
    found?.close()
  }

  /// Rings attached now.
  public var ringCount: Int { ringLock.lock(); defer { ringLock.unlock() }; return rings.count }

  /// Rings whose thread is still serving, those ended and not yet gone included.
  public var ringThreads: Int {
    ringLock.lock(); defer { ringLock.unlock() }
    var n = 0
    for r in rings where r.server.isRunning { n += 1 }
    for s in retired where s.isRunning { n += 1 }
    return n
  }

  /// Entries answered, and the most any ring found ready at once, of the rings attached and gone.
  public var ringStats: (served: Int, peakReady: Int) {
    ringLock.lock(); defer { ringLock.unlock() }
    var served = ringsServed, peak = ringsPeakReady
    for r in rings {
      served += r.server.served
      if r.server.peakReady > peak { peak = r.server.peakReady }
    }
    return (served, peak)
  }
}

extension NodeIPC.NodeHandler {
  /// A server that doesn't serve rings: the client stays on messages.
  public mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) -> NodeIPC.Bulk { throw .unsupported }
}
