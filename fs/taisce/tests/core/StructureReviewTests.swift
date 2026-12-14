// SPDX-License-Identifier: BSD-3-Clause

// Taisce's on-disk structure and crash safety: the tree under shrinking
// values, fsync's barriers and failures, the superblock copies, what a
// format leaves behind, repair, and crafted blocks. From the component
// review (docs/review.md, wave 3).
//
// A trap would end the whole test process, so those run as exit tests:
// the body must finish (returning or throwing is fine), not trap.

import TDCrypto
import Testing

@testable import Taisce

/// A device that fails what it is told to.
struct FailingDevice: BlockDevice {
  var base: MemoryDevice
  var failNextFlush = false
  var unreadable: UInt64? = nil

  var blockSize: Int { base.blockSize }
  var blockCount: UInt64 { base.blockCount }
  mutating func read(_ block: UInt64, count: Int) throws(TaisceError) -> [UInt8] {
    if let u = unreadable, u >= block, u < block + UInt64(count) { throw .io(5) }
    return try base.read(block, count: count)
  }
  mutating func write(_ block: UInt64, _ bytes: [UInt8]) throws(TaisceError) { try base.write(block, bytes) }
  mutating func flush() throws(TaisceError) {
    if failNextFlush {
      failNextFlush = false
      throw .io(5)
    }
  }
}

/// Writes `pages` (nodes, by first block) to `image`, and a superblock one
/// group on whose catalog names `root` as tree 1.
func craftTree(_ image: inout MemoryDevice, root: NodePointer, _ pages: [(UInt64, Node)]) throws {
  var sb = try Volume.newestSuperblock(&image)
  for (block, node) in pages { try image.write(block, node.page) }
  var catalog = Node(level: 0)
  _ = catalog.insert(at: 0, Engine<MemoryDevice>.idKey(1), root.encode())
  let at: UInt64 = 3000
  try image.write(at, catalog.page)
  // The crafted blocks are in use in the new group's bitmap.
  var used = try Allocator(blockCount: sb.layout.blockCount,
                           bitmap: try image.read(sb.layout.bitmapStart(txg: sb.txg), count: Int(sb.layout.bitmapBlocks)))
  for (block, _) in pages + [(at, catalog)] { used.claim(Extent(start: block, count: UInt64(Layout.nodeBlocks))) }
  sb.txg += 1
  for (i, bytes) in used.allBlocks() { try image.write(sb.layout.bitmapStart(txg: sb.txg) + i, bytes) }
  sb.bitmapChecksum = used.checksum(key: nil)
  sb.catalogRoot = pointer(at, catalog)
  try image.write(sb.layout.headSlot(txg: sb.txg), sb.encode())
}

func pointer(_ block: UInt64, _ node: Node) -> NodePointer {
  NodePointer(block: block, checksum: Checksum(of: node.page, key: nil), birth: 1)
}

// MARK: - The B+tree

/// Six 3000-byte values (two leaves under a root), then replaced by one
/// byte each, until the leaves merge and leave the root with no keys (or
/// all six are done).
func shrunkTree(stopAtKeylessRoot: Bool) throws -> Engine<MemoryDevice> {
  var e = try newEngine()
  for i in 0..<6 { try e.apply([.insert(tree: 1, key: [UInt8(i)], value: [UInt8](repeating: 1, count: 3000))]) }
  for i in 0..<6 {
    try e.apply([.insert(tree: 1, key: [UInt8(i)], value: [2])])
    let root = try e.store.node(e.root(1)!.root)
    if stopAtKeylessRoot && !root.isLeaf && root.count == 0 { break }
  }
  return e
}

@Test func shrinkingValuesLeavesATreeThatPassesItsCheck() throws {
  var e = try shrunkTree(stopAtKeylessRoot: true)
  try e.commitGroup()
  _ = try e.check()  // no internal node, the root either, is without a key
}

@Test func sixValuesShrunkInTurnDoNotTrap() async {
  await #expect(processExitsWith: .success) {
    // After the merge, later replacements leave the lone leaf under a
    // quarter full: a keyless root left above it would have it rebalanced
    // with a sibling it doesn't have.
    _ = try shrunkTree(stopAtKeylessRoot: false)
  }
}

// MARK: - Recovery

/// What's between two barriers lands in any order: the record must not be
/// in the same window as the data it names.
@Test func anFsyncCutBeforeItsBarrierKeepsTheCommittedFile() throws {
  var fs = try FileSystem.format(RecordingDevice(MemoryDevice(blocks: 4096)), label: [], uuid: Array(1...16), now: 1)
  let f = try fs.create(1, n("f"), .file, mode: 0o644, now: 2)
  let old = [UInt8](repeating: 1, count: 16_384)
  try fs.write(f, offset: 0, old, now: 3)
  try fs.sync()
  let committed = fs.engine.store.volume.device.log.count
  let layout = fs.engine.store.volume.superblock.layout
  try fs.write(f, offset: 0, [UInt8](repeating: 2, count: 16_384), now: 4)
  try fs.fsync()
  let log = fs.engine.store.volume.device.log
  // Power fails inside fsync's last flush: of the window it closes, only
  // the intent log's writes reached the disk.
  func isRecord(_ op: RecordingDevice<MemoryDevice>.Operation) -> Bool {
    if case .write(let b, _) = op { return b >= layout.intentStart && b < layout.intentStart + layout.intentBlocks }
    return false
  }
  let first = try #require(log[committed...].firstIndex(where: isRecord))
  let window = log[..<first].lastIndex(of: .flush).map { $0 + 1 } ?? 0
  let image = MemoryDevice(blocks: 4096).applying(Array(log[..<max(window, committed)]) + log[window...].filter(isRecord))
  var after = try FileSystem.mount(image)  // it mounts
  // The fsync never returned, so either contents will do; neither is lost.
  // (CrashTests' workload writes no file data, so it cannot see this.)
  var got: [UInt8] = []
  #expect(throws: Never.self, "the committed file cannot be read") { got = try after.read(f, offset: 0, count: 16_384) }
  #expect(got == old || got == [UInt8](repeating: 2, count: 16_384))
}

@Test func aNewVolumeReplaysNothingOfTheOneFormattedOver() throws {
  var old = try newEngine()
  // The old volume, in its first group: a record at txg 1, seq 0.
  try old.apply([.insert(tree: 7, key: [1], value: [0x5E])])
  try old.fsync()
  var new = try Engine.format(old.store.volume.device, label: [], uuid: Array(17...32), now: 0)
  #expect(try new.get(7, [1]) == nil, "the old volume's record replayed into the new one")
}

@Test func aNewFileSystemHoldsNoneOfTheFilesOfTheOneFormattedOver() throws {
  var old = try newFS(blocks: 4096)  // committed txg 2
  _ = try old.create(root, n("secret"), .file, mode: 0o644, now: 2)
  try old.fsync()
  let new = try FileSystem.format(old.engine.store.volume.device, label: [], uuid: Array(17...32), now: 1)
  var mounted = try FileSystem.mount(new.engine.store.volume.device)  // the next boot
  #expect(throws: TaisceError.notFound) { try mounted.lookup(root, n("secret")) }
}

/// man taisce: "A failed write to the disk stops all writing".
@Test func afterAFailedFsyncTheVolumeStillReadsBack() throws {
  var fs = try FileSystem.format(FailingDevice(base: MemoryDevice(blocks: 4096)), label: [], uuid: Array(1...16), now: 1)
  let f = try fs.create(1, n("f"), .file, mode: 0o644, now: 2)
  try fs.sync()
  try fs.write(f, offset: 0, [UInt8](repeating: 1, count: 4096), now: 3)
  fs.engine.store.volume.device.failNextFlush = true
  #expect(throws: TaisceError.io(5)) { try fs.fsync() }  // the record is on the disk all the same
  // Nothing more is written: the block the record names isn't pinned, and
  // would be rewritten in place.
  #expect(throws: TaisceError.readOnly) { try fs.write(f, offset: 0, [UInt8](repeating: 2, count: 4096), now: 4) }
  var after = try FileSystem.mount(fs.engine.store.volume.device.base)  // a crash
  #expect(throws: Never.self) { _ = try after.read(f, offset: 0, count: 4096) }
}

@Test func oneUnreadableSuperblockCopyDoesNotStopTheMount() throws {
  var e = try newEngine()
  try e.commitGroup()
  var device = FailingDevice(base: e.store.volume.device)
  device.unreadable = 0  // one of the eight copies' blocks
  #expect(throws: Never.self) { _ = try Engine.mount(device) }
}

/// The deferral that lets mount fall back a group is forgotten by a mount.
@Test func freedBlocksSurviveFallingBackAfterARemount() throws {
  var fs = try FileSystem.format(MemoryDevice(blocks: 2048), label: [], uuid: Array(1...16), now: 1)
  let f = try fs.create(1, n("f"), .file, mode: 0o644, now: 2)
  let first = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 3) }
  try fs.write(f, offset: 0, first, now: 3)
  try fs.sync()  // T1: f holds `first`
  try fs.write(f, offset: 0, [UInt8](repeating: 9, count: 200_000), now: 4)
  try fs.sync()  // T2 frees `first`'s blocks
  let t2 = fs.engine.store.volume.superblock
  var again = try FileSystem.mount(fs.engine.store.volume.device)
  let g = try again.create(1, n("g"), .file, mode: 0o644, now: 5)
  // T3, never committed: first fit takes the lowest free blocks, T1's.
  try again.write(g, offset: 0, [UInt8](repeating: 7, count: 600_000), now: 6)
  #expect(again.engine.store.volume.superblock.txg == t2.txg, "T3 not committed")
  var image = again.engine.store.volume.device
  let garbage = [UInt8](repeating: 0x5A, count: 4096)
  try image.write(t2.layout.headSlot(txg: t2.txg), garbage)
  try image.write(t2.layout.footerSlot(txg: t2.txg), garbage)
  var back = try FileSystem.mount(image)
  #expect(back.engine.store.volume.superblock.txg == t2.txg - 1)
  #expect(try back.read(f, offset: 0, count: 200_000) == first)
}

/// State constructed, not reached: if takeSnapshot's second commit failed
/// for space, its record would stay pending, a later fsync would log it, and
/// replay, which leaves newestSnapshot at what the mount found, would free
/// blocks the replayed snapshot sees.
@Test func aReplayedSnapshotRecordProtectsItsBlocks() throws {
  var e = try newEngine()
  try e.apply([.insert(tree: 1, key: [1], value: [1])])
  try e.commitGroup()
  let sb = e.store.volume.superblock
  let s = SnapshotRecord(txg: sb.txg, time: 0, catalog: sb.catalogRoot, name: [])
  e.store.newestSnapshot = s.txg
  try e.apply([.insert(tree: Engine<MemoryDevice>.snapshotTree, key: Engine<MemoryDevice>.idKey(s.txg), value: s.encode())])
  try e.apply([.insert(tree: 1, key: [1], value: [2])])  // lets the snapshot's node go
  try e.fsync()
  var after = try Engine<MemoryDevice>.mount(e.store.volume.device)
  _ = try after.check()  // the snapshot's nodes are still in use
}

@Test func aForgedPlainSuperblockDoesNotHideAnEncryptedVolume() throws {
  let key = VolumeKey([UInt8](repeating: 3, count: 32))
  let slot = Keybag.Slot.passphrase(n("p"), key: key, salt: Array(repeating: 7, count: 32), iterations: 1)
  let e = try Engine.format(SealedDevice(MemoryDevice(blocks: 1024), sealing: Sealing(key)), label: [],
                            uuid: Array(1...16), now: 0, keybag: Keybag([slot]))
  var image = e.store.volume.device.base
  var forged = Superblock(layout: e.store.volume.superblock.layout, uuid: Array(1...16), label: [], createdNs: 0)
  forged.txg = 100
  try image.write(forged.layout.headSlot(txg: forged.txg), forged.encode())
  // fs(4) reads this, unsealed, to decide whether to ask for a key.
  #expect(try Volume.newestSuperblock(&image).keybag != nil, "the volume now reads as plain")
  // man taisce: "mounting takes the newest copy that holds".
  #expect(throws: Never.self) { _ = try Engine.mount(SealedDevice(image, sealing: Sealing(key))) }
}

// MARK: - Crafted blocks

/// A superblock with a good checksum and one bad field, in slot 0.
func craftSuperblock(_ image: inout MemoryDevice, at offset: Int, _ value: UInt64) throws {
  let sb = try Volume.newestSuperblock(&image)
  var b = sb.encode()
  b.put(value, at: offset)
  let c = Checksum(of: Array(b[..<Superblock.checksumOffset]), key: nil)
  b.put(c.a, at: Superblock.checksumOffset)
  b.put(c.b, at: Superblock.checksumOffset + 8)
  for slot in 0..<Layout.ringSlots { try image.write(slot, b) }
}

@Test func aSuperblockWithAHugeBitmapIsRefused() async {
  await #expect(processExitsWith: .success) {
    var image = try newEngine().store.volume.device
    try craftSuperblock(&image, at: 32, 1 << 63)  // bitmapBlocks
    do { _ = try Engine.mount(image) } catch {}
  }
}

@Test func aSuperblockWithTheLastGroupNumberIsRefused() async {
  await #expect(processExitsWith: .success) {
    var image = try newEngine().store.volume.device
    try craftSuperblock(&image, at: 16, .max)  // txg
    do { _ = try Engine.mount(image) } catch {}
  }
}

/// A volume with one intent record holding `op`.
func craftRecord(_ op: IntentOp) throws -> MemoryDevice {
  var e = try newEngine()
  try e.commitGroup()
  let sb = e.store.volume.superblock
  let record = IntentLog.encode(IntentLog.Record(txg: sb.txg, seq: 0, nextInode: 2, ops: [op]), key: nil)
  try e.store.volume.device.write(sb.layout.intentStart, record)
  return e.store.volume.device
}

@Test func anIntentRecordAllocatingPastTheVolumeIsRefused() async {
  await #expect(processExitsWith: .success) {
    let image = try craftRecord(IntentOp(messages: [], allocated: [Extent(start: 1 << 40, count: 1)], freed: []))
    do { _ = try Engine.mount(image) } catch {}
  }
}

@Test func anIntentRecordFreeingAWrappingExtentIsRefused() async {
  await #expect(processExitsWith: .success) {
    let image = try craftRecord(IntentOp(messages: [], allocated: [],
                                         freed: [Freed(Extent(start: .max - 1, count: 5), birth: 0)]))
    do { _ = try Engine.mount(image) } catch {}
  }
}

@Test func aNodeThatPointsBackAtACachedBlockIsRefused() async {
  await #expect(processExitsWith: .success) {
    var image = try newEngine().store.volume.device
    // The root's child is the root's own block, under any checksum, which
    // the cache answers by block alone: only the level refuses it.
    var root = Node(level: 1)
    root.setChild(0, NodePointer(block: 2000, checksum: .zero, birth: 1))
    _ = root.insert(at: 0, [5], right: NodePointer(block: 2000, checksum: .zero, birth: 1))
    try craftTree(&image, root: pointer(2000, root), [(2000, root)])
    var e = try Engine.mount(image)
    do { _ = try e.scan(1, from: []) } catch {}
  }
}

@Test func aChildAtTheWrongLevelIsRefused() throws {
  var image = try newEngine().store.volume.device
  var leaf = Node(level: 0)
  _ = leaf.insert(at: 0, [1], [1])
  var root = Node(level: 9)  // over a leaf
  root.setChild(0, pointer(2004, leaf))
  _ = root.insert(at: 0, [5], right: pointer(2004, leaf))
  try craftTree(&image, root: pointer(2000, root), [(2000, root), (2004, leaf)])
  var e = try Engine.mount(image)
  #expect(throws: TaisceError.corrupt(.node)) { _ = try e.get(1, [1]) }
}

@Test func aChildPointerPastTheDeviceIsRefusedAtCommit() async {
  await #expect(processExitsWith: .success) {
    var image = try newEngine().store.volume.device
    // A leaf over a quarter full, so the insert leaves its sibling unread.
    var leaf = Node(level: 0)
    _ = leaf.insert(at: 0, [1], [UInt8](repeating: 1, count: 3000))
    _ = leaf.insert(at: 1, [3], [UInt8](repeating: 1, count: 3000))
    var root = Node(level: 1)
    root.setChild(0, pointer(2004, leaf))
    // Never read, so never checked, until the commit walks the root.
    _ = root.insert(at: 0, [5], right: NodePointer(block: 1 << 40, checksum: .zero, birth: 1))
    try craftTree(&image, root: pointer(2000, root), [(2000, root), (2004, leaf)])
    var e = try Engine.mount(image)
    do {
      try e.apply([.insert(tree: 1, key: [2], value: [2])])
      try e.commitGroup()
    } catch {}
  }
}

// MARK: - Through the file system

/// The same keyless root through the file system's own calls: attributes
/// made large, then small.
@Test func attributesShrunkInTurnDoNotTrap() async {
  await #expect(processExitsWith: .success) {
    var fs = try newFS(blocks: 4096)
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    for i in 0..<8 { try fs.setAttribute(f, n("user:a\(i)"), .bytes([UInt8](repeating: 1, count: 2000)), now: 3) }
    for i in 0..<8 { try fs.setAttribute(f, n("user:a\(i)"), .int64(1), now: 4) }
    try fs.sync()
    try fs.check()
  }
}

/// The keyless root is committed, so it outlasts the mount that made it.
@Test func aKeylessRootOnDiskStillTakesShrinkingWritesAfterARemount() async {
  await #expect(processExitsWith: .success) {
    var fs = try newFS(blocks: 4096)
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    for i in 0..<8 { try fs.setAttribute(f, n("user:a\(i)"), .bytes([UInt8](repeating: 1, count: 2000)), now: 3) }
    for i in 0..<2 { try fs.setAttribute(f, n("user:a\(i)"), .int64(1), now: 4) }
    try fs.sync()
    var again = try FileSystem.mount(fs.engine.store.volume.device)
    for i in 2..<8 { try again.setAttribute(f, n("user:a\(i)"), .int64(1), now: 5) }
  }
}

/// A walk's depth is bounded by the levels, not by what the disk chains
/// together: here a chain of nodes with one child each.
@Test func aLongChainOfNodesIsRefusedNotRecursedInto() async {
  await #expect(processExitsWith: .success) {
    var image = try newEngine(blocks: 32_768).store.volume.device
    var leaf = Node(level: 0)
    _ = leaf.insert(at: 0, [1], [1])
    var pages: [(UInt64, Node)] = [(4000, leaf)]
    var below = pointer(4000, leaf)
    for i in 1...6000 {
      var node = Node(level: 1)
      node.setChild(0, below)
      let at = 4000 + UInt64(i * Layout.nodeBlocks)
      pages.append((at, node))
      below = pointer(at, node)
    }
    try craftTree(&image, root: below, pages)
    var e = try Engine.mount(image)
    do { _ = try e.scan(1, from: []) } catch {}
  }
}

/// vx fsck's own walk over a child past the device.
@Test func theCheckRefusesAChildPointerPastTheDevice() async {
  await #expect(processExitsWith: .success) {
    var image = try newEngine().store.volume.device
    var leaf = Node(level: 0)
    _ = leaf.insert(at: 0, [1], [UInt8](repeating: 1, count: 3000))
    _ = leaf.insert(at: 1, [3], [UInt8](repeating: 1, count: 3000))
    var top = Node(level: 1)
    top.setChild(0, pointer(2004, leaf))
    _ = top.insert(at: 0, [5], right: NodePointer(block: 1 << 40, checksum: .zero, birth: 1))
    try craftTree(&image, root: pointer(2000, top), [(2000, top), (2004, leaf)])
    var e = try Engine.mount(image)
    do { _ = try e.check() } catch {}
  }
}

// MARK: - Repair and the rest

/// Both copies of the slot the next group would be in: the volume may be
/// newer than anything that can be read.
@Test func theNewestGroupUnreadableRefusesTheMount() throws {
  var e = try newEngine()
  try e.apply([.insert(tree: 1, key: [1], value: [1])])
  try e.commitGroup()
  let sb = e.store.volume.superblock
  var device = SlotFailingDevice(base: e.store.volume.device,
                                 unreadable: [sb.layout.headSlot(txg: sb.txg), sb.layout.footerSlot(txg: sb.txg)])
  #expect(throws: TaisceError.io(5)) { _ = try Volume.newestSuperblock(&device) }
}

struct SlotFailingDevice: BlockDevice {
  var base: MemoryDevice
  var unreadable: [UInt64]
  var blockSize: Int { base.blockSize }
  var blockCount: UInt64 { base.blockCount }
  mutating func read(_ block: UInt64, count: Int) throws(TaisceError) -> [UInt8] {
    for u in unreadable where u >= block && u < block + UInt64(count) { throw .io(5) }
    return try base.read(block, count: count)
  }
  mutating func write(_ block: UInt64, _ bytes: [UInt8]) throws(TaisceError) { try base.write(block, bytes) }
  mutating func flush() throws(TaisceError) {}
}

/// A volume with files, a snapshot that alone sees some blocks, and an
/// fsynced write not yet committed.
func repairWorkload() throws -> (MemoryDevice, UInt64) {
  var fs = try newFS(blocks: 4096)
  let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
  try fs.write(f, offset: 0, [UInt8](repeating: 1, count: 100_000), now: 2)
  try fs.sync()
  try fs.engine.takeSnapshot(name: n("s"), now: 3)
  try fs.write(f, offset: 0, [UInt8](repeating: 2, count: 100_000), now: 4)
  try fs.sync()
  try fs.write(f, offset: 0, [UInt8](repeating: 3, count: 5000), now: 5)
  try fs.fsync()
  return (fs.engine.store.volume.device, f)
}

@Test func aDamagedBitmapIsRebuiltFromTheTrees() throws {
  var (image, f) = try repairWorkload()
  var clean = image
  #expect(try Engine<MemoryDevice>.rebuildBitmap(&clean) == false, "a sound volume is left alone")
  #expect(clean.storage == image.storage)
  let sb = try Volume.newestSuperblock(&image)
  let region = sb.layout.bitmapStart(txg: sb.txg)
  try image.write(region, [UInt8](repeating: 0, count: 4096))
  #expect(throws: TaisceError.corrupt(.bitmapChecksum)) { _ = try FileSystem.mount(image) }
  #expect(try Engine<MemoryDevice>.rebuildBitmap(&image) == true)
  var after = try FileSystem.mount(image)
  #expect(after.engine.store.volume.superblock.txg >= sb.txg)
  #expect(try after.read(f, offset: 0, count: 5000) == [UInt8](repeating: 3, count: 5000), "the record replayed")
  try after.check()
}

/// A superblock that names a bitmap with a leak in it: the rebuilt one has
/// another checksum, and the same group's superblock takes it.
@Test func aRebuildRewritesTheSuperblockWhenTheBitmapItNamesWasWrong() throws {
  var (image, _) = try repairWorkload()
  var sb = try Volume.newestSuperblock(&image)
  let region = sb.layout.bitmapStart(txg: sb.txg)
  var leaked = try Allocator(blockCount: sb.layout.blockCount,
                             bitmap: try image.read(region, count: Int(sb.layout.bitmapBlocks)))
  leaked.claim(Extent(start: 3500, count: 8))
  for (i, bytes) in leaked.allBlocks() { try image.write(region + i, bytes) }
  sb.bitmapChecksum = leaked.checksum(key: nil)
  try image.write(sb.layout.headSlot(txg: sb.txg), sb.encode())
  try image.write(sb.layout.footerSlot(txg: sb.txg), sb.encode())
  #expect(try Engine<MemoryDevice>.rebuildBitmap(&image) == true)
  var after = try FileSystem.mount(image)
  try after.check()
}

/// Blocks held back for a fall back come back once a group commits, even
/// one with nothing else to write.
@Test func blocksHeldForAFallBackComeBack() throws {
  var fs = try newFS(blocks: 2048)
  let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
  try fs.write(f, offset: 0, [UInt8](repeating: 1, count: 2_000_000), now: 3)
  try fs.sync()
  try fs.unlink(root, n("f"), now: 4)
  try fs.sync()
  var again = try FileSystem.mount(fs.engine.store.volume.device)
  #expect(again.engine.store.volume.allocator.fallbackCount > 400)
  try again.engine.reclaim()
  #expect(again.engine.store.volume.allocator.waitingCount == 0)
  try again.check()
}

/// With a key, a plain volume still says it is plain.
@Test func aKeyForAPlainVolumeIsInvalid() throws {
  let e = try newEngine(blocks: 1024)
  let key = VolumeKey([UInt8](repeating: 3, count: 32))
  #expect(throws: TaisceError.invalid) { _ = try Engine.mount(SealedDevice(e.store.volume.device, sealing: Sealing(key))) }
}

/// Records that name the same great run over and over cost what the
/// records take, not a word a block each time.
@Test func runsOfBlocksKeepWhatTheyAreGiven() throws {
  var runs = BlockRuns()
  var rng = SplitMix(state: 11)
  var model = [Bool](repeating: false, count: 300)
  for _ in 0..<400 {
    let start = UInt64(rng.below(280)), count = UInt64(rng.below(20))
    let e = Extent(start: start, count: count)
    let gaps = runs.gaps(e).flatMap { Array($0.start..<$0.end) }
    #expect(gaps == (e.start..<e.end).filter { !model[Int($0)] })
    if rng.below(2) == 0 {
      runs.insert(e)
      for b in e.start..<e.end { model[Int(b)] = true }
    }
    #expect(runs.runs.flatMap { Array($0.start..<$0.end) } == (0..<UInt64(300)).filter { model[Int($0)] })
    #expect(zip(runs.runs, runs.runs.dropFirst()).allSatisfy { $0.end < $1.start })
  }
}

@Test func aSuperblockWithARegionOfTheWrongSizeIsRefused() throws {
  for (offset, value) in [(32, UInt64(40)), (200, UInt64(2000))] {  // bitmap blocks, intent blocks
    var image = try newEngine().store.volume.device
    try craftSuperblock(&image, at: offset, value)
    // Slots 0 to 3 hold the crafted copy.
    #expect(throws: TaisceError.corrupt(.superblockLayout)) { _ = try Volume.newestSuperblock(&image) }
  }
}

@Test func aDeadlistRowPastTheVolumeFailsTheCheck() async {
  await #expect(processExitsWith: .success) {
    var e = try newEngine()
    try e.apply([.insert(tree: Engine<MemoryDevice>.deadlist, key: Engine<MemoryDevice>.deadKey(5, 1, 3000),
                         value: Engine<MemoryDevice>.u64(.max))])
    #expect(throws: TaisceError.corrupt(.catalog)) { _ = try e.check() }
  }
}

/// A mount judges the group before by the plain hash of its stored bitmap:
/// the checksum a commit makes from its per-block subtrees must be that,
/// on a bitmap of more than one block too.
@Test func theBitmapsChecksumIsTheHashOfItsStoredWords() {
  let blocks: UInt64 = 100_000
  var a = Allocator(blockCount: blocks, reserved: 10)
  for start: UInt64 in [100, 33_000, 70_001, 99_990] { a.claim(Extent(start: start, count: 7)) }
  let stored = a.allBlocks().flatMap { $0.bytes }
  let words = Int((blocks + 63) / 64) * 8
  #expect(words > Layout.blockSize * 2)
  for key in [nil, BLAKE3Key([UInt8](repeating: 9, count: 32))] {
    var one = a  // its cached subtrees are one key's
    #expect(one.checksum(key: key) == Checksum(of: Array(stored[0..<words]), key: key))
  }
}
