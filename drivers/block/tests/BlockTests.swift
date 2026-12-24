// SPDX-License-Identifier: BSD-3-Clause

// The block class (D106) over a disk in memory that records its requests
// and, when asked, answers them later and newest first: ctl's lines, a
// GPT's partitions as files and their bounds, reads at any offset and
// writes only of whole sectors, ring entries answered out of order, a
// flush that starts only once the writes before it are done, and Taisce's
// writes and barriers reaching the disk as its crash harness models them.

import Foundation
import FsServer
import IPC
import Node
@testable import Sd
import Sys
import Taisce
import Testing

/// A disk in memory of 512-byte sectors that logs each write as it ends
/// (`write SECTOR COUNT`) and each flush as it starts. `later`: requests
/// are answered on a thread of its own, newest first.
final class RecordedDisk: Disk, @unchecked Sendable {
  let name = "test0"
  let sectors: UInt64
  let sectorSize = 512
  let readOnly: Bool
  let storage: Locked<[UInt8]>
  let log = Locked<[String]>([])
  let held = Locked<[() -> Void]>([])
  let inFlight = Locked(0)
  let flushedEarly = Locked(false)
  let stopped = Locked(false)
  let later: Bool
  let writablePart: (first: UInt64, last: UInt64)?

  init(sectors: UInt64, later: Bool = false, readOnly: Bool = false, part: (first: UInt64, last: UInt64)? = nil) {
    self.readOnly = readOnly
    self.sectors = sectors
    self.later = later
    writablePart = part
    storage = Locked([UInt8](repeating: 0, count: Int(sectors) * 512))
    if later {
      let held = self.held, stopped = self.stopped
      Thread.detachNewThread {
        while !stopped.withLock({ $0 }) {
          if let next = held.withLock({ $0.popLast() }) { next() } else { usleep(100) }
        }
      }
    }
  }

  deinit { stopped.withLock { $0 = true } }

  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    let count = data.count / sectorSize
    guard data.count % sectorSize == 0, sector + UInt64(count) <= sectors else { return done(.invalid) }
    inFlight.withLock { $0 += 1 }
    let work = { [self] in
      let at = Int(sector) * sectorSize
      storage.withLock { s in
        s.withUnsafeMutableBytes { b in
          if op == .read {
            data.bytes.baseAddress!.copyMemory(from: b.baseAddress! + at, byteCount: data.count)
          } else {
            (b.baseAddress! + at).copyMemory(from: data.bytes.baseAddress!, byteCount: data.count)
          }
        }
      }
      if op == .write { log.withLock { $0.append("write \(sector) \(count)") } }
      inFlight.withLock { $0 -= 1 }
      done(nil)
    }
    if stopped.withLock({ $0 }) || !later { work() } else { held.withLock { $0.append(work) } }
  }

  func reset() {}

  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    if inFlight.withLock({ $0 }) != 0 { flushedEarly.withLock { $0 = true } }
    log.withLock { $0.append("flush") }
    done(nil)
  }

  func bytes(_ sector: UInt64, _ count: Int) -> [UInt8] {
    storage.withLock { Array($0[(Int(sector) * 512)..<(Int(sector) * 512 + count)]) }
  }
}

/// A unit over `disk`, on a dispatcher of its own.
final class Served: @unchecked Sendable {
  let unit: SdUnit
  let dispatcher: IPCDispatcher
  let running: Bool
  let over = DispatchSemaphore(value: 0)
  let wedged = Locked(false)

  /// Not `running`: it takes requests and never serves one.
  init(_ disk: Disk, running: Bool = true) throws {
    self.running = running
    dispatcher = try IPCDispatcher()
    unit = SdUnit(disk, dispatcher: dispatcher)
    let d = dispatcher
    guard running else { return }
    let over = self.over, wedged = self.wedged
    _ = try Sys.Thread.spawn {
      try? d.run()
      if !wedged.withLock({ $0 }) { d.removeAll() }
      over.signal()
    }.release()
  }

  /// Ends it as its program's end does: every channel it served is closed.
  func end() {
    if running {
      dispatcher.stop()
      over.wait()
      over.signal()
    }
    dispatcher.removeAll()
  }

  /// It takes nothing more, and its channels stay open.
  func wedge() {
    wedged.withLock { $0 = true }
    dispatcher.stop()
    over.wait()
    over.signal()
  }

  func open(_ name: String) throws -> NodeIPC.NodeClient {
    var dir = NodeIPC.NodeClient(channel: try unit.channel())
    return try dir.open(name)
  }

  func names() throws -> [String] {
    let ns = Namespace()
    try ns.mount(try unit.channel(), at: "/sd")
    return try ns.list("/sd").map(\.name)
  }

  deinit { dispatcher.stop() }
}

/// A GPT on `disk`'s storage: a header at sector 1 and 128 entries from
/// sector 2, each (name, first, last).
func writeGPT(_ disk: RecordedDisk, _ parts: [(String, UInt64, UInt64)]) {
  var header = [UInt8](repeating: 0, count: 512)
  header.replaceSubrange(0..<8, with: Array("EFI PART".utf8))
  func put(_ b: inout [UInt8], _ at: Int, _ v: UInt64, _ width: Int) {
    for i in 0..<width { b[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
  }
  put(&header, 8, 0x0001_0000, 4)
  put(&header, 12, 92, 4)
  put(&header, 72, 2, 8)
  put(&header, 80, 128, 4)
  put(&header, 84, 128, 4)
  var table = [UInt8](repeating: 0, count: 128 * 128)
  for (i, p) in parts.enumerated() {
    let e = i * 128
    table[e] = 0xAF  // a type: anything not zero
    put(&table, e + 32, p.1, 8)
    put(&table, e + 40, p.2, 8)
    for (j, u) in p.0.utf16.enumerated() { put(&table, e + 56 + 2 * j, UInt64(u), 2) }
  }
  put(&header, 88, UInt64(GPT.crc32(table)), 4)
  put(&header, 16, UInt64(GPT.crc32(Array(header[0..<92]))), 4)
  disk.storage.withLock { s in
    s.replaceSubrange(512..<1024, with: header)
    s.replaceSubrange(1024..<(1024 + table.count), with: table)
  }
}

@Test func aBlankDiskIsItsCtlAndData() throws {
  let s = try Served(RecordedDisk(sectors: 2048))
  #expect(try s.names() == ["ctl", "data"])
  var ctl = try s.open("ctl")
  #expect(try ctl.readText() == "inquiry test0\ngeometry 2048 512\nalignment 512 0\npart data 0 2048\nreadonly 0\n")
  var data = try s.open("data")
  #expect(try data.stat(fields: NodeIPC.Fields.size).size == 2048 * 512)
}

@Test func aGPTsPartitionsAreFilesWithinTheirBounds() throws {
  let disk = RecordedDisk(sectors: 4096)
  writeGPT(disk, [("esp", 34, 99), ("taisce", 100, 1099), ("data", 1100, 1199), ("", 1200, 1299)])
  let s = try Served(disk)
  #expect(try s.names() == ["ctl", "data", "esp", "taisce", "data3", "part4"])
  var ctl = try s.open("ctl")
  #expect(try ctl.readText() == """
    inquiry test0
    geometry 4096 512
    alignment 512 0
    part data 0 4096
    part esp 34 100
    part taisce 100 1100
    part data3 1100 1200
    part part4 1200 1300
    readonly 0

    """)
  var taisce = try s.open("taisce")
  #expect(try taisce.stat(fields: NodeIPC.Fields.size).size == 1000 * 512)
  let block = [UInt8](repeating: 7, count: 1024)
  #expect(try taisce.write(offset: 0, block) == 1024)
  #expect(disk.bytes(100, 1024) == block)
  // A write that runs past the partition's end is cut short there.
  #expect(try taisce.write(offset: 999 * 512, block) == 512)
  #expect(disk.bytes(1100, 512) == [UInt8](repeating: 0, count: 512))
  #expect(try taisce.write(offset: 1000 * 512, block) == 0)
}

@Test func aGPTWithAWrongCRCIsNoTable() throws {
  for at in [512 + 16, 1024 + 40] {  // the header's CRC; an entry, under the table's
    let disk = RecordedDisk(sectors: 4096)
    writeGPT(disk, [("esp", 34, 99), ("taisce", 100, 1099)])
    disk.storage.withLock { s in s[at] ^= 1 }
    #expect(try Served(disk).names() == ["ctl", "data"])
  }
}

@Test func readsMayBeAtAnyOffsetAndWritesAreWholeSectors() throws {
  let disk = RecordedDisk(sectors: 64)
  disk.storage.withLock { s in for i in s.indices { s[i] = UInt8(truncatingIfNeeded: i &* 7) } }
  let s = try Served(disk)
  var data = try s.open("data")
  #expect(try data.read(offset: 700, max: 1000) == disk.bytes(0, 1700).suffix(1000).map { $0 })
  #expect(try data.read(offset: 64 * 512 - 10, max: 100).count == 10)
  #expect(throws: (any Error).self) { try data.write(offset: 3, [UInt8](repeating: 1, count: 512)) }
  #expect(throws: (any Error).self) { try data.write(offset: 512, [UInt8](repeating: 1, count: 100)) }
  // ctl takes `flush`, and nothing else.
  var ctl = try s.open("ctl")
  #expect(try ctl.write(offset: 0, Array("flush".utf8)) == 5)
  #expect(throws: (any Error).self) { try ctl.write(offset: 0, Array("part x 1 2".utf8)) }
}

@Test func ringEntriesAreAnsweredInAnyOrder() throws {
  NodeFile.ringTimeout = 120_000_000_000
  let disk = RecordedDisk(sectors: 16384, later: true)
  writeGPT(disk, [("taisce", 4096, 12287)])
  let s = try Served(disk)
  let bytes = (0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ $0 >> 9) }
  var out = NodeFile(try s.open("taisce"))
  var at = 0
  while at < bytes.count {
    let n = Swift.min(NodeFile.preferredIO, bytes.count - at)
    try out.write(offset: UInt64(at), Array(bytes[at..<at + n]))
    at += n
  }
  try out.finish()
  let onRing = out.onRing
  #expect(onRing)
  #expect(disk.bytes(4096, bytes.count) == bytes)
  // Some writes ended before ones started ahead of them.
  let sectors = disk.log.withLock { $0 }.compactMap { line -> UInt64? in
    let w = line.split(separator: " ")
    return w.first == "write" ? UInt64(w[1]) : nil
  }
  #expect(sectors != sectors.sorted())
  var back = NodeFile(try s.open("taisce"))
  var read: [UInt8] = []
  while read.count < bytes.count {
    let b = try back.read(offset: UInt64(read.count), max: NodeFile.preferredIO)
    if b.isEmpty { break }
    read += b
  }
  #expect(Array(read.prefix(bytes.count)) == bytes)  // the partition goes on past them
}

@Test func aFlushStartsOnlyOnceTheWritesBeforeItAreDone() throws {
  let disk = RecordedDisk(sectors: 8192, later: true)
  let s = try Served(disk)
  var device = try NodeDevice(try s.open("data").takeChannel(), ctl: try s.open("ctl").takeChannel())
  for i in 0..<20 { try device.write(UInt64(i * 16), [UInt8](repeating: UInt8(i), count: 16 * 4096)) }
  try device.flush()
  let early = disk.flushedEarly.withLock { $0 }
  #expect(!early)
  let log = disk.log.withLock { $0 }
  #expect(log.last == "flush")
  #expect(log.filter { $0.hasPrefix("write") }.count >= 20)
}

/// Taisce's writes and barriers, from a workload of groups and an fsync,
/// in the order the crash harness records them (RecordingDevice), block
/// by block: what the harness proves is what the disk is given.
@Test func taisceReachesTheDiskAsItsCrashHarnessModels() throws {
  func workload<D: BlockDevice>(_ fs: inout FileSystem<D>) throws {
    let dir = try fs.create(FileSystem<D>.root, Array("d".utf8), .directory, mode: 0o755, now: 2)
    for i in 0..<6 {
      let f = try fs.create(dir, Array("f\(i)".utf8), .file, mode: 0o644, now: 3)
      try fs.write(f, offset: 0, [UInt8](repeating: UInt8(i), count: 40_000 + i * 9000), now: 4)
      if i % 2 == 1 { try fs.sync() }
      if i == 4 { try fs.fsync() }
    }
    try fs.sync()
  }
  // Straight onto a recording device.
  var direct = try FileSystem.format(RecordingDevice(MemoryDevice(blocks: 1024)), label: Array("t".utf8),
                                     uuid: Array(1...16), now: 1)
  try workload(&direct)
  var expected: [String] = []
  for op in direct.engine.store.volume.device.log {
    switch op {
    case .write(let block, let bytes): for b in 0..<UInt64(bytes.count / 4096) { expected.append("\(block + b)") }
    case .flush: expected.append("flush")
    }
  }
  // Through fs(4)'s device and the block class, onto a disk of 512-byte
  // sectors.
  let disk = RecordedDisk(sectors: 1024 * 8)
  let s = try Served(disk)
  let device = try NodeDevice(try s.open("data").takeChannel(), ctl: try s.open("ctl").takeChannel())
  var through = try FileSystem.format(device, label: Array("t".utf8), uuid: Array(1...16), now: 1)
  try workload(&through)
  var seen: [String] = []
  for line in disk.log.withLock({ $0 }) {
    let w = line.split(separator: " ")
    if w.first == "flush" { seen.append("flush"); continue }
    let sector = UInt64(w[1])!, count = UInt64(w[2])!
    for b in 0..<(count / 8) { seen.append("\(sector / 8 + b)") }
  }
  #expect(seen == expected)
  #expect(disk.bytes(0, 1024 * 4096) == direct.engine.store.volume.device.base.storage)
}

/// A unit mounted in a service's tree, as ramdisk(4) serves it, opens and
/// walks through the tree: the launcher mounts `ramdisk/sdZ0`.
@Test func aUnitMountedInATreeOpensThroughIt() throws {
  // The unit on a dispatcher of its own: the tree waits on its own
  // thread for the mounted channel's answers.
  let s = try Served(RecordedDisk(sectors: 64))
  let dispatcher = try IPCDispatcher()
  let tree = NodeTree(dispatcher: dispatcher)
  _ = tree.mount("sdZ0", try s.unit.channel())
  let d = dispatcher
  _ = try Sys.Thread.spawn { try? d.run() }.release()
  defer { dispatcher.stop() }
  let ends = try Channel.create()
  try tree.serve(ends.b)
  var root = NodeIPC.NodeClient(channel: ends.a)
  var sd = try root.open("sdZ0")
  #expect(try sd.stat(fields: 0).qid.kind == .directory)
  var ctl = try root.open("sdZ0/ctl")
  #expect(try ctl.readText().hasPrefix("inquiry test0\n"))
  var data = try sd.open("data")
  #expect(try data.read(offset: 0, max: 16) == [UInt8](repeating: 0, count: 16))
}

/// What `vx disk` writes, the block class reads: its partitions, named,
/// where the table puts them.
@Test func vxDisksTableIsReadAsItsPartitions() throws {
  let disk = RecordedDisk(sectors: 131072)
  let writes = try GPT.table([GPT.Partition(name: "esp", sectors: 16384), GPT.Partition(name: "taisce", sectors: nil)],
                             sectors: 131072) { [UInt8](repeating: 9, count: 16) }
  disk.storage.withLock { s in for w in writes { s.replaceSubrange(Int(w.offset)..<(Int(w.offset) + w.bytes.count), with: w.bytes) } }
  let s = try Served(disk)
  #expect(s.unit.partitions == [SdPartition(name: "data", start: 0, end: 131072),
                                SdPartition(name: "esp", start: 2048, end: 18432),
                                SdPartition(name: "taisce", start: 18432, end: 131072 - 33)])
}

/// ".." is no name on the wire (node(5)).
@Test func aUnitRefusesDotDot() throws {
  let s = try Served(RecordedDisk(sectors: 2048))
  var ctl = try s.open("ctl")
  var refused: NodeIPC.NodeError? = nil
  do throws(NodeIPC.NodeClient.Failure) {
    _ = try ctl.run([.walk(names: [".."])])
  } catch {
    if case .remote(let e) = error { refused = e }
  }
  #expect(refused == .badName)
}

// MARK: Hostile disks, and the deadline

/// A disk that claims `sectors` and reads as zeros: what a device's
/// capacity field can say (virtio's and NVMe's 64 bits, SCSI's READ
/// CAPACITY(16)).
final class VastDisk: Disk, @unchecked Sendable {
  let name = "vast"
  let sectors: UInt64
  let sectorSize = 512
  let readOnly = false
  init(_ sectors: UInt64) { self.sectors = sectors }
  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    data.bytes.initializeMemory(as: UInt8.self, repeating: 0)
    done(nil)
  }
  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) { done(nil) }
  func reset() {}
}

/// A capacity whose bytes don't fit 64 bits is not to end the driver (a
/// USB stick's ends xhci, keyboard and all).
@Test func aCapacityPastWhatBytesCanCountDoesNotEndTheDriver() async {
  await #expect(processExitsWith: .success) {
    let s = try Served(VastDisk(1 << 56))
    var data = try s.open("data")
    _ = try? data.stat(fields: NodeIPC.Fields.size)
  }
}

/// A disk whose reads can be made to fail.
final class FailingDisk: Disk, @unchecked Sendable {
  let base = RecordedDisk(sectors: 4096)
  let fail = Locked(false)
  var name: String { base.name }
  var sectors: UInt64 { base.sectors }
  var sectorSize: Int { base.sectorSize }
  var readOnly: Bool { false }
  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    if op == .read && fail.withLock({ $0 }) { return done(.io) }
    base.start(op, sector: sector, data, done: done)
  }
  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) { base.flush(done: done) }
  func reset() {}
}

/// A `reread` whose reads fail says so and keeps the partitions, rather
/// than taking the failure for a disk with no table.
@Test func aRereadThatCannotReadTheTableFails() throws {
  let disk = FailingDisk()
  writeGPT(disk.base, [("taisce", 100, 1099)])
  let s = try Served(disk)
  disk.fail.withLock { $0 = true }
  var ctl = try s.open("ctl")
  #expect(throws: (any Error).self) { try ctl.write(offset: 0, Array("reread".utf8)) }
  #expect(s.unit.partitions.map(\.name) == ["data", "taisce"])
}

/// A partition's name from the table adds no line of its own to ctl.
@Test func aPartitionsNameAddsNoLineToCtl() throws {
  let disk = RecordedDisk(sectors: 4096)
  writeGPT(disk, [("x\npart data 34 100", 200, 299)])
  let s = try Served(disk)
  var ctl = try s.open("ctl")
  let parts = try ctl.readText().split(separator: "\n").filter { $0.hasPrefix("part ") }
  #expect(parts.count == 2, "ctl has \(parts)")
}

/// Every partition is served under a name of its own, so each can be
/// opened: the number that tells a second of one name apart may make a
/// name another entry already has.
@Test func everyPartitionHasANameOfItsOwn() throws {
  let disk = RecordedDisk(sectors: 4096)
  writeGPT(disk, [("x3", 100, 199), ("x", 200, 299), ("x", 300, 399)])
  let s = try Served(disk)
  let names = s.unit.partitions.map(\.name)
  #expect(Set(names).count == names.count, "names \(names)")
}

/// Spaces and control bytes in a name are served as `_`, so a `ctl` line is
/// four words.
@Test func spacesInANameAreServedAsUnderscores() throws {
  let disk = RecordedDisk(sectors: 4096)
  writeGPT(disk, [("EFI System", 100, 199), ("EFI System", 200, 299)])
  let s = try Served(disk)
  #expect(s.unit.partitions.map(\.name) == ["data", "EFI_System", "EFI_System2"])
}

/// A disk that answers nothing until it is reset, which fails what it holds.
final class SilentDisk: Disk, @unchecked Sendable {
  let name = "silent0"
  let sectors: UInt64 = 1 << 20
  let sectorSize = 512
  let readOnly = false
  let held = Locked<[@Sendable (NodeIPC.NodeError?) -> Void]>([])
  let resets = Locked(0)
  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    held.withLock { $0.append(done) }
  }
  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) { held.withLock { $0.append(done) } }
  func reset() {
    resets.withLock { $0 += 1 }
    let all = held.withLock { h in
      defer { h = [] }
      return h
    }
    for done in all { done(.io) }
  }
}

/// A request unanswered for 30 s, and a second for each MiB outstanding
/// with it, has its disk reset, once; one answered in time doesn't.
@Test func aRequestPastItsDeadlineResetsItsDisk() {
  let time = Locked<Int64>(0)
  let deadline = SdDeadline(now: { time.withLock { $0 } }, watches: false)
  let disk = SilentDisk()
  let watched = Watched(disk, deadline)
  let answers = Locked<[NodeIPC.NodeError?]>([])
  var small = [UInt8](repeating: 0, count: 512)
  var large = [UInt8](repeating: 0, count: 4 << 20)
  small.withUnsafeMutableBytes { b in
    watched.start(.read, sector: 0, unsafe SectorBuffer(b)) { e in answers.withLock { $0.append(e) } }
    time.withLock { $0 = 29_000_000_000 }
    deadline.check()
    #expect(disk.resets.withLock { $0 } == 0)
    time.withLock { $0 = 30_000_000_000 }
    deadline.check()
    deadline.check()
    #expect(disk.resets.withLock { $0 } == 1)
    #expect(answers.withLock { $0 } == [.io])
  }
  large.withUnsafeMutableBytes { b in
    watched.start(.write, sector: 0, unsafe SectorBuffer(b)) { e in answers.withLock { $0.append(e) } }
    time.withLock { $0 = 63_000_000_000 }  // 33 s on, of 34
    deadline.check()
    #expect(disk.resets.withLock { $0 } == 1)
    time.withLock { $0 = 64_000_000_000 }
    deadline.check()
    #expect(disk.resets.withLock { $0 } == 2)
  }
  // Answered in time: nothing to reset for.
  watched.flush { _ in }
  let done = disk.held.withLock { $0.removeLast() }
  done(nil)
  time.withLock { $0 = 1000_000_000_000 }
  deadline.check()
  #expect(disk.resets.withLock { $0 } == 2)
}

/// A read-only disk with a part that may be written: the partition that lies in it is, and ctl names it; the disk whole,
/// and a partition with a sector outside, are not, wherever in them a write would fall.
@Test func onlyAPartitionWhollyInTheWritablePartIsWritten() throws {
  let disk = RecordedDisk(sectors: 4096, readOnly: true, part: (100, 1099))
  writeGPT(disk, [("esp", 34, 99), ("taisce", 100, 1099), ("across", 1000, 1100), ("inner", 200, 299)])
  let s = try Served(disk)
  var ctl = try s.open("ctl")
  let text = try ctl.readText()
  #expect(text.hasSuffix("readonly 1\nwritable taisce\nwritable inner\n"))
  let control = try #require(SdControl(text))
  #expect(control.readOnly && !control.isReadOnly("taisce") && !control.isReadOnly("inner"))
  #expect(control.isReadOnly("data") && control.isReadOnly("esp") && control.isReadOnly("across") && control.isReadOnly("gone"))
  let block = [UInt8](repeating: 7, count: 512)
  for (name, sector) in [("data", 500), ("esp", 0), ("across", 10)] {
    var f = try s.open(name)
    #expect(throws: (any Error).self) { try f.write(offset: UInt64(sector) * 512, block) }
  }
  #expect(disk.bytes(500, 512) == [UInt8](repeating: 0, count: 512) && disk.bytes(1010, 512) == [UInt8](repeating: 0, count: 512))
  var taisce = try s.open("taisce")
  #expect(try taisce.write(offset: 999 * 512, block) == 512)
  #expect(disk.bytes(1099, 512) == block)
}
