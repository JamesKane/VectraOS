// SPDX-License-Identifier: BSD-3-Clause

// The component review's checks on fs (docs/review.md): each says what the
// service should do and, until it is fixed, doesn't. The ones that stop
// the process run in a process of their own (exit tests).

import Foundation
import Fs
import FsServer
import IPC
import Node
import Sd
import Sys
import Taisce
import Testing

/// Runs `body` and drops what it answered: the check is that the service
/// is still there to answer the next request.
func answers(_ v: Volume) -> Bool {
  (try? v.ns.list("/data")) != nil
}

/// A write whose end is past the last offset is refused, not a trap that
/// takes the file system with it.
@Test func aWriteAtTheTopOfTheOffsetsIsRefused() async {
  await #expect(processExitsWith: .success) {
    let v = try Volume(try Disk())
    var a = try v.ns.create("/data/a", kind: .file)
    _ = try? a.run([.write(offset: .max - 4, data: [UInt8](repeating: 1, count: 10))])
    #expect(answers(v))
  }
}

/// A length a client sets is refused or served: reading the file after
/// doesn't stop the service.
@Test func aHugeLengthDoesNotStopTheService() async {
  await #expect(processExitsWith: .success) {
    let v = try Volume(try Disk())
    var a = try v.ns.create("/data/a", kind: .file)
    try a.write(offset: 0, [1])
    _ = try? v.ns.wstat("/data/a", NodeIPC.Wstat(size: .max))
    var again = try v.ns.open("/data/a")
    _ = try? again.read(offset: 0, max: 10)
    #expect(answers(v))
  }
}

/// `memory` of a file longer than any memory is refused.
@Test func memoryOfAHugeFileIsRefused() async {
  await #expect(processExitsWith: .success) {
    let v = try Volume(try Disk())
    var a = try v.ns.create("/data/a", kind: .file)
    // Past what is cached: refused.
    #expect(throws: (any Error).self) { try v.ns.wstat("/data/a", NodeIPC.Wstat(size: 1 << 62)) }
    // Sparse and within it, but more than memory() copies.
    try v.ns.wstat("/data/a", NodeIPC.Wstat(size: 1 << 40))
    #expect(throws: (any Error).self) { _ = try a.memory(executable: false) }
    #expect(answers(v))
  }
}

/// A listing of the snapshots' top from the last cursor gives nothing.
@Test func aSnapshotListingFromTheLastCursorIsServed() async {
  await #expect(processExitsWith: .success) {
    let v = try Volume(try Disk())
    var top = NodeIPC.NodeClient(channel: try v.service.snapshotRoot())
    _ = try? top.run([.readdir(cursor: .max, max: 10, fields: 0)])
    #expect(answers(v))
  }
}

/// A write of nothing past a file's end changes neither its size nor what
/// reading it gives.
@Test func anEmptyWritePastTheEndChangesNothing() throws {
  let v = try Volume(try Disk())
  var a = try v.ns.create("/data/a", kind: .file)
  try a.write(offset: 0, Array("hello".utf8))
  _ = try a.run([.write(offset: 100, data: [])])
  #expect(try a.stat().size == 5)
  #expect(try a.read(offset: 0, max: 200) == Array("hello".utf8))
}

/// A file a client has mapped, changed by a received stream, reads as
/// received.
@Test func aReceivedChangeReachesAMappedFile() throws {
  let a = try Volume(try Disk(blocks: 4096))
  let b = try Volume(try Disk(blocks: 4096))
  let ns = Namespace()
  try ns.mount(try a.root(), at: "/a", create: true)
  try ns.mount(try a.service.sendRoot(), at: "/a-send", create: true)
  try ns.mount(try b.root(), at: "/b", create: true)
  try ns.mount(try b.service.receiveRoot(), at: "/b-receive", create: true)
  var f = try ns.create("/a/f", kind: .file)
  try f.write(offset: 0, Array("first\n".utf8))
  try a.service.control("snap")
  #expect(waitFor(a, "snapshots 1"))
  let first = String(a.service.status.split(separator: "\n").first { $0.hasPrefix("snap ") }!.split(separator: " ")[1])
  try copyStream(ns, first, from: "/a-send", to: "/b-receive/a")
  #expect(waitFor(b, "receive a to txg"))
  let files = FileCache(ns)
  #expect(try files.read("/b/recv/a/f", count: 100) == Array("first\n".utf8))

  try f.write(offset: 0, Array("second\n".utf8))
  try a.service.control("snap")
  #expect(waitFor(a, "snapshots 2"))
  let second = String(a.service.status.split(separator: "\n").last { $0.hasPrefix("snap ") }!.split(separator: " ")[1])
  try copyStream(ns, first + " " + second, from: "/a-send", to: "/b-receive/a")
  #expect(waitFor(b, "snapshots 2"))
  #expect(try text(ns, "/b/recv/a/f") == "second\n")
  #expect(try files.read("/b/recv/a/f", count: 100) == Array("second\n".utf8))
}

/// However many files clients hold mapped, another's write is kept: with
/// as many as the cache keeps (4096), the next file's VMO is let go as soon
/// as it is made, and what is written into it is never written back.
@Test func aWriteIsKeptWhileManyFilesAreMapped() throws {
  let v = try Volume(try Disk(blocks: 8192))
  var root = FsIPC.DirectoryClient(channel: try v.root())
  // Four clients, each at its own limit of mapped files.
  let spaces = (0..<4).map { _ in Namespace() }
  for ns in spaces { try ns.mount(try v.root(), at: "/data", create: true) }
  let files = spaces.map { FileCache($0, capacity: 5000) }
  for i in 0..<4096 {
    _ = try root.makeFile("m\(i)")
    _ = try files[i / 1024].read("/data/m\(i)", count: 1)
  }
  #expect(v.service.mappedFiles == 4096)
  var a = try v.ns.create("/data/new", kind: .file)
  try a.write(offset: 0, Array("hello".utf8))
  #expect(try text(v.ns, "/data/new") == "hello")
  var d = FsIPC.DirectoryClient(channel: try v.root())
  try d.sync()
  #expect(try text(v.ns, "/data/new") == "hello")
}

/// A listing served once whole is served again: what is kept is cut into
/// messages as the first pass was.
@Test func aKeptListingWithAttributesFitsItsMessages() throws {
  let v = try Volume(try Disk(blocks: 4096))
  var root = FsIPC.DirectoryClient(channel: try v.root())
  for i in 0..<300 {
    var f = try root.makeFile("f\(i)")
    try f.setAttribute(.string("Audio:Note", String(repeating: "x", count: 200)))
  }
  #expect(throws: Never.self) { _ = try root.listAll(attributes: ["Audio:Note"]) }  // kept as it is served
  #expect(throws: Never.self) { _ = try root.listAll(attributes: ["Audio:Note"]) }  // from what is kept
}

/// `slot add passphrase` refuses an empty one, which no unlock takes: with
/// it in the keybag, `slot remove` of the others locks the volume for good.
@Test func anEmptyPassphraseIsNoSlot() throws {
  let disk = try Disk()
  let opening = try Opening(keybag: nil, encrypted: true, device: "/dev/sdZ0/data")
  try opening.control("unlock words")
  let (key, made) = opening.waitForKey()
  let keybag = try #require(made)
  let device = VolumeDevice(try NodeDevice(try disk.partition(), ctl: try disk.open("ctl")), sealing: Sealing(key))
  let fs = try FileSystem.format(device, label: Array("data".utf8), uuid: Array(1...16), now: 1, keybag: keybag)
  let dispatcher = try IPCDispatcher()
  let service = try FsService(fs, device: "/dev/sdZ0/data", dispatcher: dispatcher, key: key)
  opening.serving(service)
  let running = Running(dispatcher)
  defer { running.stop() }
  // A newline ends the passphrase: what follows it is not part of it.
  #expect(throws: NodeError.self) { try opening.control("slot add passphrase\nwords") }
}

/// Set once the disk's `flush` is to fail.
final class Failing: @unchecked Sendable {
  private let lock = NSLock()
  private var on = false
  var fails: Bool {
    get { lock.withLock { on } }
    set { lock.withLock { on = newValue } }
  }
}

/// `ctl`'s `sync` answers that it is on the disk only if it is.
@Test func aFailedSyncIsSaid() throws {
  let disk = try Disk()
  let failing = Failing()
  let treeDispatcher = try IPCDispatcher()
  let tree = NodeTree(dispatcher: treeDispatcher)
  tree.text("ctl", read: { "" }, write: { (_: String) throws(NodeIPC.NodeError) in
    if failing.fails { throw .io }
  })
  let ends = try Channel.create()
  try tree.serve(ends.b)
  let treeRunning = Running(treeDispatcher)
  defer { treeRunning.stop() }
  var top = NodeIPC.NodeClient(channel: ends.a)
  let ctl = try top.open("ctl").takeChannel()
  let device = VolumeDevice(try NodeDevice(try disk.partition(), ctl: ctl))
  let fs = try FileSystem.format(device, label: Array("data".utf8), uuid: Array(1...16), now: 1)
  let dispatcher = try IPCDispatcher()
  let service = try FsService(fs, device: "/dev/sdZ0/data", dispatcher: dispatcher)
  let running = Running(dispatcher)
  defer { running.stop() }
  let ns = Namespace()
  try ns.mount(try service.root(), at: "/data", create: true)
  failing.fails = true  // before the change, so no commit can take it first
  _ = try ns.create("/data/a", kind: .file)
  #expect(throws: NodeError.io) { try service.control("sync") }
  #expect(service.status.contains("sync failed"))
}

/// With no volume there is nothing to sync, so a restart's `shutdown` line
/// is taken; every other command is refused.
@Test func withoutAVolumeOnlySyncIsTaken() throws {
  try FsService.controlWithoutVolume("sync")
  try FsService.controlWithoutVolume("sync\n")
  for line in ["", "sync now", "syncs", "snap", "unsnap 2026/1030", "unlock words", "rebuild-bitmap", "slot remove 1"] {
    #expect(throws: NodeError.unsupported) { try FsService.controlWithoutVolume(line) }
  }
}

/// A `clone` the service can't serve leaves the file's open count as it
/// was: an open file still outlives its name.
@Test func aCloneThatCannotBeServedLeavesTheFileOpen() throws {
  let v = try Volume(try Disk())
  var a = try v.ns.create("/data/a", kind: .file)
  try a.write(offset: 0, Array("still here".utf8))
  let before = sessions(v)
  // An end with no WAIT right: the dispatcher can't bind it.
  let ends = try Channel.create()
  let bad = try ends.b.replace([.transfer, .read, .write])
  try a.clone(bad)
  _ = try a.stat()  // after the clone, on the same channel
  #expect(sessions(v) == before)
  var data = try v.ns.open("/data")
  try data.remove("a")
  #expect(try a.readText() == "still here")
}

/// The messages waiting on `end`, read and dropped.
func drain(_ end: borrowing Handle) -> Int {
  var n = 0
  while let message = try? Channel.read(end) {
    for h in message.handles { Sys.close(raw: h) }
    n += 1
  }
  return n
}

/// A client that reads nothing is never left more messages than a channel
/// holds (3500): past that the kernel's policy exception kills the writer
/// (channel(2), D213), and with it the file system. A watched directory's
/// changes stop at the limit with one `overflow`; a live query's matches
/// wait, and all come to a reader that says it has read, as does the whole
/// query again after more changes than wait.
@Test func aClientThatReadsNothingIsNotWrittenPastTheLimit() throws {
  let v = try Volume(try Disk(blocks: 8192))
  var watcher = NodeIPC.NodeClient(channel: try v.root())
  _ = try watcher.run([.watch(since: 0)])
  var root = FsIPC.DirectoryClient(channel: try v.root())
  // Two: the first is answered after what was queued before it, the
  // second after what that round queued.
  func barrier() throws {
    try root.sync()
    try root.sync()
  }
  for i in 0..<3600 { _ = try root.makeFile("f\(i)") }
  try barrier()
  // Read to the `overflow` (the deadline only ends a check that would
  // hang); then nothing more is on its way.
  var seen: [NodeIPC.ChangeKind] = []
  while seen.last != .overflow {
    guard case .changed(let c)? = try? watcher.nextEvent(deadline: Clock.monotonic() + 30_000_000_000) else { break }
    seen.append(c.kind)
  }
  try barrier()
  while let e = try? watcher.nextEvent(deadline: 0) { if case .changed(let c) = e { seen.append(c.kind) } }
  #expect(seen.count == ChangeQueue.cap + 1)
  #expect(seen.last == .overflow)
  #expect(seen.filter { $0 == .overflow }.count == 1)

  var live = FsIPC.LiveQueryClient(channel: try root.live("size >= 0", scan: false))
  try barrier()
  // What waits unread, however far the service has got: never past the cap.
  var first: [FsIPC.QueryChange] = []
  while let e = try? live.nextEvent(deadline: 0) { if case .changed(let c) = e { first.append(c) } }
  #expect(first.count <= ChangeQueue.cap)
  // A reader that says it has read gets the rest. Each turn waits for one
  // event (the deadline only ends a check that would hang).
  func read(into got: inout [FsIPC.QueryChange], until done: ([FsIPC.QueryChange]) -> Bool) throws {
    while !done(got) {
      try live.heard()
      guard case .changed(let c)? = try? live.nextEvent(deadline: Clock.monotonic() + 30_000_000_000) else { return }
      got.append(c)
    }
  }
  try read(into: &first) { $0.last?.kind == .current }
  #expect(first.filter { $0.kind == .added }.count >= 3600)
  #expect(first.last?.kind == .current)

  // Unread again, and more changes than wait: the query comes anew.
  for i in 3600..<5700 { _ = try root.makeFile("f\(i)") }
  var after: [FsIPC.QueryChange] = []
  try read(into: &after) { got in
    got.last?.kind == .current && got.contains { $0.kind == .reset }
  }
  let reset = after.lastIndex { $0.kind == .reset }
  #expect(reset != nil)
  if let reset { #expect(after[reset...].filter { $0.kind == .added }.count >= 5700) }
  #expect(after.last?.kind == .current)
}

/// Two sets of an attribute close together (Settings' delay set and put
/// back): each is its own change to a watcher of the folder, none folded
/// into one already sent, so a follower that reads the value after every
/// change ends with the last.
@Test func everySetOfAnAttributeReachesAWatcher() throws {
  let v = try Volume(try Disk())
  var root = FsIPC.DirectoryClient(channel: try v.root())
  var file = try root.makeFile("Keyboard")
  try root.sync()
  var watcher = NodeIPC.NodeClient(channel: try v.root())
  _ = try watcher.run([.watch(since: 0)])
  func value(_ n: UInt8) -> FsIPC.Attribute { FsIPC.Attribute(name: "Keyboard:RepeatDelay", kind: 2, value: [n, 0, 0, 0, 0, 0, 0, 0]) }
  for round in 0..<200 {
    try file.setAttribute(value(30))
    try file.setAttribute(value(50))
    var read: [UInt8] = []
    for _ in 0..<2 {
      // (The deadline only ends a check that would hang.)
      guard case .changed(let c)? = try? watcher.nextEvent(deadline: Clock.monotonic() + 30_000_000_000) else {
        Issue.record("round \(round): a set was never announced")
        return
      }
      #expect(c.kind == .modified)
      read = try file.getAttribute("Keyboard:RepeatDelay").value
    }
    #expect(read.first == 50)
  }
}

/// What one channel's clients may hold open is bounded, and the rest of the
/// service goes on: mapped files here, past 1024.
@Test func aClientsMappedFilesAreBounded() throws {
  let v = try Volume(try Disk(blocks: 8192))
  var root = FsIPC.DirectoryClient(channel: try v.root())
  let ns = Namespace()
  try ns.mount(try v.root(), at: "/data", create: true)
  var mapped = 0
  for i in 0..<1030 {
    _ = try root.makeFile("q\(i)")
    var c = FsIPC.FileClient(channel: try ns.connect("/data/q\(i)"))
    if (try? c.map()) != nil { mapped += 1 }
  }
  #expect(mapped == 1024)
  #expect(answers(v))
}

/// A snapshot being sent is not deleted, or its send says it has been.
@Test func aSendOfADeletedSnapshotEnds() throws {
  let v = try Volume(try Disk())
  var a = try v.ns.create("/data/a", kind: .file)
  try a.write(offset: 0, Array("kept".utf8))
  try v.service.control("snap")
  #expect(waitFor(v, "snapshots 1"))
  let name = String(v.service.status.split(separator: "\n").first { $0.hasPrefix("snap ") }!.split(separator: " ")[1])
  var send = NodeIPC.NodeClient(channel: try v.service.sendRoot())
  try send.write(offset: 0, Array(name.utf8))
  do {
    try v.service.control("unsnap " + name)
  } catch {
    return  // refused at once
  }
  #expect(waitFor(v, "unsnap " + name))  // done or failed
  if v.service.status.contains(" deleted") {
    #expect(throws: (any Error).self) { _ = try send.read(offset: 0, max: 4096) }
  }
}

/// A node whose attributes don't fit one message is stat'ed or refused:
/// the channel that asked is still served.
@Test func aStatOfLargeAttributesKeepsTheChannel() throws {
  let v = try Volume(try Disk(blocks: 4096))
  var a = try v.ns.create("/data/a", kind: .file)
  var f = FsIPC.FileClient(channel: try v.ns.connect("/data/a"))
  for name in ["Audio:One", "Audio:Two"] { try f.setAttribute(.string(name, String(repeating: "x", count: 40_000))) }
  _ = try? a.stat()
  #expect(try a.stat(fields: NodeIPC.Fields.size).size == 0)
}

/// With --encrypt a plain volume is refused, and a volume that can't be
/// mounted says why and takes no unlock.
@Test func aVolumeThatCannotBeMountedSaysWhy() throws {
  let disk = try Disk()
  _ = try Volume(disk)  // formatted plain
  var probe = VolumeDevice(try NodeDevice(try disk.partition(), ctl: try disk.open("ctl")))
  let found = try Taisce.Volume.newestSuperblock(&probe)
  #expect(Opening.refusal(found: found, encrypt: true) != nil)
  #expect(Opening.refusal(found: found, encrypt: false) == nil)
  #expect(Opening.refusal(found: nil, encrypt: true) == nil)

  let opening = try Opening(keybag: nil, encrypted: false, device: "/dev/sdZ0/data")
  opening.failed("a plain volume")
  #expect(opening.status.contains("volume failed"))
  #expect(opening.status.contains("error a plain volume"))
  #expect(throws: NodeError.invalid) { try opening.control("unlock words") }
  // Only a damaged bitmap is mended.
  #expect(throws: NodeError.unsupported) { try opening.control("rebuild-bitmap") }
}

/// A damaged free-space bitmap waits, said in `status`, for
/// `rebuild-bitmap`, then the volume mounts with what it held.
@Test func aDamagedBitmapWaitsForItsRebuild() throws {
  let disk = try Disk()
  do {
    let v = try Volume(disk)
    var a = try v.ns.create("/data/a", kind: .file)
    try a.write(offset: 0, Array("kept".utf8))
    var root = FsIPC.DirectoryClient(channel: try v.root())
    try root.sync()
  }
  let partition = try NodeDevice(try disk.partition(), ctl: try disk.open("ctl"))
  var damaged = VolumeDevice(partition)
  let superblock = try Taisce.Volume.newestSuperblock(&damaged)
  try damaged.write(superblock.layout.bitmapStart(txg: superblock.txg), [UInt8](repeating: 0, count: 4096))

  let opening = try Opening(keybag: nil, encrypted: false, device: "/dev/sdZ0/data")
  let mounted = DispatchSemaphore(value: 0)
  nonisolated(unsafe) var found = false
  Foundation.Thread {
    var fs = opening.mount({ VolumeDevice(partition) }, cacheBytes: 1 << 20, words: { "\($0)" })
    if var volume = fs.take() {
      let root = FileSystem<VolumeDevice>.root
      found = (try? volume.read(volume.lookup(root, Array("a".utf8)), offset: 0, count: 4)) == Array("kept".utf8)
    }
    mounted.signal()
  }.start()
  // The deadline only ends a check that would hang.
  for _ in 0..<3000 where !opening.status.contains("rebuild-bitmap") { usleep(10_000) }
  #expect(opening.status.contains("volume failed"))
  try opening.control("rebuild-bitmap")
  #expect(mounted.wait(timeout: .now() + 30) == .success)
  #expect(found)
}

/// Each program's channel, opened through fs's tree (whose mount channel
/// forwards every program's walks), has limits of its own.
@Test func eachChannelThroughTheTreeHasItsOwnLimits() throws {
  let v = try Volume(try Disk(blocks: 8192))
  let dispatcher = try IPCDispatcher()
  let tree = NodeTree(dispatcher: dispatcher)
  let mounted = try Channel.create(), export = try Channel.create()
  try v.service.serveRoot(mounted.b)
  tree.mount("volume", mounted.a, removeWhenGone: false)
  try tree.serve(export.b)
  let running = Running(dispatcher)
  defer { running.stop() }

  var client = NodeIPC.NodeClient(channel: export.a)
  let spaces = [Namespace(), Namespace()]
  for ns in spaces { try ns.mount(try client.open("volume").takeChannel(), at: "/data", create: true) }
  var root = FsIPC.DirectoryClient(channel: try v.root())
  for i in 0..<1025 { _ = try root.makeFile("q\(i)") }
  var mapped = 0
  for i in 0..<1025 {
    var f = FsIPC.FileClient(channel: try spaces[0].connect("/data/q\(i)"))
    if (try? f.map()) != nil { mapped += 1 }
  }
  #expect(mapped == 1024)
  var other = FsIPC.FileClient(channel: try spaces[1].connect("/data/q1024"))
  #expect(throws: Never.self) { _ = try other.map() }
}
