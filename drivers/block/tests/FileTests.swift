// SPDX-License-Identifier: BSD-3-Clause

// A disk's client (SdControl, SdFile): what it takes from a `ctl`, above all
// that a disk is read-only unless it says otherwise; and that a file held
// while its driver ends goes on with the one that follows, on the same disk
// only.

import IPC
import Node
@testable import Sd
import Sys
import Testing

@Test func aDiskIsReadOnlyUnlessItSaysOtherwise() throws {
  let head = "inquiry x\ngeometry 2048 512\nalignment 512 0\npart data 0 2048\npart esp 34 100\n"
  let c = try #require(SdControl(head + "readonly 0\n"))
  #expect(!c.readOnly && c.sectors == 2048 && c.sectorSize == 512)
  #expect(c.partitions == [SdPartition(name: "data", start: 0, end: 2048), SdPartition(name: "esp", start: 34, end: 100)])
  for line in ["", "readonly 1\n", "readonly\n", "readonly 00\n", "readonly 0 0\n", "readonly no\n", "readonly 0\nreadonly 1\n",
               "readonly 1\nreadonly 0\n", "readonly 0\nreadonly 0\n", "Readonly 0\n", "part readonly 0 1\n"] {
    #expect(try #require(SdControl(head + line)).readOnly, "\(line)")
  }
  for text in ["", "readonly 0\n", "geometry 1 512", "geometry x 512\n", "geometry 1 100\n", "geometry 1 512\ngeometry 2 512\n"] {
    #expect((SdControl(text) == nil) == (text != "geometry 1 512"), "\(text)")
  }
}

/// Units served as a driver serves them, in a tree mounted at /dev; `start`
/// stands for a driver's restart.
private final class Driver: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  let ns = Namespace()
  var served: Served?
  var node: TreeNode?

  init() throws {
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
    let ends = try Channel.create()
    try tree.serve(ends.b)
    let d = dispatcher
    _ = try Sys.Thread.spawn { try? d.run() }.release()
    try ns.mount(ends.a, at: "/dev")
  }

  func start(_ disk: Disk, running: Bool = true) throws {
    stop()
    let s = try Served(disk, running: running)
    served = s
    node = tree.mount("sdF0", try s.unit.channel())
  }

  func stop() {
    if let node { tree.remove(node) }
    node = nil
    served?.end()
    served = nil
  }

  deinit { dispatcher.stop() }
}

private func disk(_ parts: [(String, UInt64, UInt64)], readOnly: Bool = false) -> RecordedDisk {
  let d = RecordedDisk(sectors: 4096, readOnly: readOnly)
  writeGPT(d, parts)
  return d
}

private func refusal(_ body: () throws(NodeIPC.NodeError) -> Void) -> NodeIPC.NodeError? {
  do throws(NodeIPC.NodeError) { try body() } catch { return error }
  return nil
}

@Test func aFileReadsAndWritesByMessageAndOnARing() throws {
  let d = disk([("esp", 34, 99), ("taisce", 100, 3999)])
  let driver = try Driver()
  try driver.start(d)
  let file = try SdFile("/dev/sdF0/taisce", in: driver.ns)
  #expect(file.size == 3900 * 512 && file.sectorSize == 512 && !file.readOnly)
  let long = (0..<300_000 / 512 * 512).map { UInt8(truncatingIfNeeded: $0 / 7) }
  try file.write(at: 512, [UInt8](repeating: 3, count: 1024))
  #expect(d.bytes(101, 1024) == [UInt8](repeating: 3, count: 1024))
  try file.write(at: 51200, long)
  #expect(try file.read(at: 51200, count: long.count) == long)
  #expect(d.bytes(200, long.count) == long)
  try file.flush()
  #expect(d.log.withLock { $0.last } == "flush")
  // Cut at its end; a write past it, or of part of a sector, isn't sent.
  #expect(try file.read(at: file.size - 10, count: 100).count == 10)
  #expect(try file.read(at: file.size, count: 1).isEmpty)
  #expect(refusal { () throws(NodeIPC.NodeError) in try file.write(at: file.size, [UInt8](repeating: 0, count: 512)) } == .invalid)
  #expect(refusal { () throws(NodeIPC.NodeError) in try file.write(at: 0, [1, 2, 3]) } == .invalid)
}

@Test func aReadOnlyDisksFileRefusesAWrite() throws {
  let d = disk([("taisce", 100, 3999)], readOnly: true)
  let driver = try Driver()
  try driver.start(d)
  let file = try SdFile("/dev/sdF0/taisce", in: driver.ns)
  #expect(file.readOnly)
  #expect(refusal { () throws(NodeIPC.NodeError) in try file.write(at: 0, [UInt8](repeating: 1, count: 512)) } == .denied)
  // Asked past the client, the unit refuses it.
  var data = try driver.ns.open("/dev/sdF0/taisce")
  #expect(throws: (any Error).self) { try data.write(offset: 0, [UInt8](repeating: 1, count: 512)) }
  #expect(d.log.withLock { !$0.contains { $0.hasPrefix("write") } })
}

@Test func aFileHeldComesBackWithItsDriver() throws {
  let d = disk([("taisce", 100, 3999)])
  let driver = try Driver()
  try driver.start(d)
  let file = try SdFile("/dev/sdF0/taisce", in: driver.ns)
  try file.write(at: 0, [UInt8](repeating: 5, count: 65536))
  try driver.start(d)
  #expect(try file.read(at: 0, count: 65536) == [UInt8](repeating: 5, count: 65536))
  #expect(file.reopened == 1)
  try driver.start(d)
  try file.write(at: 512, [UInt8](repeating: 6, count: 512))
  #expect(d.bytes(101, 512) == [UInt8](repeating: 6, count: 512))
  #expect(file.reopened == 2)
}

/// Another disk where the first was, or a table changed under it: nothing is
/// read from or written to what is there now.
@Test func aFileDoesNotGoOnWithAnotherDisk() throws {
  let first = disk([("taisce", 100, 3999)])
  let others = [disk([("taisce", 200, 3999)]), disk([("other", 100, 3999)]), disk([("taisce", 100, 3999)], readOnly: true)]
  for other in others {
    let driver = try Driver()
    try driver.start(first)
    let file = try SdFile("/dev/sdF0/taisce", in: driver.ns, patience: 200_000_000)
    try driver.start(other)
    #expect(refusal { () throws(NodeIPC.NodeError) in try file.write(at: 0, [UInt8](repeating: 1, count: 512)) } == .io)
    #expect(file.reopened == 0)
    #expect(other.log.withLock { $0.isEmpty })
  }
}

@Test func aFileWhoseDriverStaysAwayFails() throws {
  let driver = try Driver()
  try driver.start(disk([("taisce", 100, 3999)]))
  let file = try SdFile("/dev/sdF0/taisce", in: driver.ns, patience: 200_000_000)
  driver.stop()
  #expect(refusal { () throws(NodeIPC.NodeError) in _ = try file.read(at: 0, count: 512) } == .io)
  // Its driver back, the next request finds it.
  try driver.start(disk([("taisce", 100, 3999)]))
  #expect(try file.read(at: 0, count: 512).count == 512)
}

/// A driver that is started again and never comes to serve: every request,
/// and an open, ends all the same, and once there is one that serves, the
/// file goes on.
@Test func aDriverThatNeverServesDoesNotHoldARequestForGood() throws {
  let d = disk([("taisce", 100, 3999)])
  let driver = try Driver()
  try driver.start(d)
  let file = try SdFile("/dev/sdF0/taisce", in: driver.ns, patience: 200_000_000)
  try driver.start(d, running: false)
  #expect(refusal { () throws(NodeIPC.NodeError) in _ = try file.read(at: 0, count: 512) } == .io)
  #expect(refusal { () throws(NodeIPC.NodeError) in try file.write(at: 0, [UInt8](repeating: 1, count: 512)) } == .io)
  #expect(refusal { () throws(NodeIPC.NodeError) in try file.flush() } == .io)
  #expect(d.log.withLock { $0.isEmpty })
  #expect(throws: NamespaceError.transport(.timedOut)) { _ = try SdFile("/dev/sdF0/taisce", in: driver.ns, patience: 200_000_000) }
  #expect(SdControl.read("/dev/sdF0", in: driver.ns, patience: 200_000_000) == nil)
  try driver.start(d)
  var tries = 0
  while tries < 20, refusal({ () throws(NodeIPC.NodeError) in try file.write(at: 0, [UInt8](repeating: 2, count: 512)) }) != nil { tries += 1 }
  #expect(file.reopened == 1 && d.bytes(100, 512) == [UInt8](repeating: 2, count: 512))
}

/// A driver that is there and stops taking calls: the call ends too.
@Test func aCallNoDriverTakesTimesOut() throws {
  let d = disk([("taisce", 100, 3999)])
  let driver = try Driver()
  try driver.start(d)
  let file = try SdFile("/dev/sdF0/taisce", in: driver.ns, patience: 200_000_000)
  let served = try #require(driver.served)
  served.wedge()
  #expect(refusal { () throws(NodeIPC.NodeError) in _ = try file.read(at: 0, count: 512) } == .io)
  #expect(file.reopened == 0 && file.lost == .timedOut)
}
