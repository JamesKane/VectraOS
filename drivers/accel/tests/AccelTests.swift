// SPDX-License-Identifier: BSD-3-Clause

// The accelerator class (D208) over a software backend: the files and what `clone` makes, a model attached and
// loaded, jobs through the rings (their buffers, completions, fences and ownership), the refusals, abort and close,
// and the memory budget. The backend adds one to each byte of a tensor, where a real one would run a network, so a
// test sees that the job ran on the buffers it was given and nowhere else.

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import AccelClass
import HostSystem
import IPC
import Node
import Sys
import Testing

typealias Client = NodeIPC.NodeClient

// MARK: The software backend

/// A model of one or two inputs of 64 bytes and an output of 16: the container is "SOFT" and the input count.
final class SoftModel: AccelModel, @unchecked Sendable {
  let inputs: [TensorInfo]
  let outputs = [TensorInfo(index: 0, size: 16, dataType: "u8", scaleBits: 0x3F80_0000, zeroPoint: 0)]
  let bytes = 8192
  let loadMilliseconds: Int64 = 3
  let owner: SoftBackend
  /// While set, a job waits until it is aborted.
  let hold: Bool

  init(owner: SoftBackend, inputCount: Int, hold: Bool, inputSize: Int) {
    self.owner = owner
    self.hold = hold
    inputs = (0..<inputCount).map { TensorInfo(index: $0, size: inputSize, dataType: "s8", scaleBits: 0x3F80_0000, zeroPoint: 0) }
  }

  func run(inputs: [UInt64], outputs: [UInt64], stop: StopFlag) -> JobOutcome {
    if hold {
      let deadline = Clock.monotonic() + 5_000_000_000
      while !stop.isRaised && Clock.monotonic() < deadline { sched_yield() }
      if stop.isRaised { return JobOutcome(status: AccelCode.aborted, microseconds: 0, text: "aborted") }
      return JobOutcome(status: AccelCode.timedOut, microseconds: 0, text: "no abort")
    }
    owner.lock.withLock { owner.runs += 1 }
    let source = unsafe UnsafeRawPointer(bitPattern: UInt(inputs[0]))!
    let target = unsafe UnsafeMutableRawPointer(bitPattern: UInt(outputs[0]))!
    for i in 0..<16 {
      let v = unsafe source.load(fromByteOffset: i, as: UInt8.self)
      unsafe target.storeBytes(of: v &+ 1, toByteOffset: i, as: UInt8.self)
    }
    return JobOutcome(status: 0, microseconds: 42)
  }

  func release() { owner.lock.withLock { owner.released += 1 } }
}

final class Pinned: @unchecked Sendable {
  let mapping: Mapping
  init(_ m: consuming Mapping) { mapping = m }
}

final class SoftBackend: AccelBackend, @unchecked Sendable {
  let name = "soft"
  let target = "S1"
  let cores = 2
  let kinds = ["vxm soft S1"]
  let budgetPrefix = "accel.soft"
  var ready = true
  let lock = Lock()
  var mappings: [UInt32: Pinned] = [:]
  var next: UInt32 = 1
  var runs = 0
  var released = 0
  var loads = 0
  /// Pins refused, for a test of a buffer the device can't reach.
  var refusePins = false

  var pinned: Int { lock.withLock { mappings.count } }

  func load(_ image: ModelImage) throws(AccelError) -> AccelModel {
    guard image.count >= 8, unsafe image.base.load(as: UInt32.self) == 0x5446_4F53 else {
      throw AccelError(AccelCode.unsupported, "not a soft model")
    }
    let count = Int(unsafe image.base.load(fromByteOffset: 4, as: UInt8.self))
    let hold = unsafe image.base.load(fromByteOffset: 5, as: UInt8.self) != 0
    guard count >= 1, count <= 2 else { throw AccelError(AccelCode.unsupported, "inputs \(count)") }
    lock.withLock { loads += 1 }
    let big = unsafe image.base.load(fromByteOffset: 6, as: UInt8.self) != 0
    return SoftModel(owner: self, inputCount: count, hold: hold, inputSize: big ? 8192 : 64)
  }

  func pin(_ vmo: borrowing Handle, size: Int) -> PinnedBuffer? {
    if refusePins { return nil }
    guard let m = try? VMO.map(vmo, length: size) else { return nil }
    let address = UInt64(UInt(bitPattern: unsafe m.address))
    let box = Pinned(m)
    return lock.withLock {
      let token = next
      next += 1
      mappings[token] = box
      return PinnedBuffer(token: token, base: address)
    }
  }

  func unpin(_ token: UInt32) { lock.withLock { mappings[token] = nil } }
}

// MARK: A service and its clients

final class Harness: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  let device: AccelDevice
  let backend: SoftBackend

  var thread: pthread_t?
  var stopped = false

  init(budget: Int = 64 << 20, backend: SoftBackend = SoftBackend()) throws {
    self.backend = backend
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
    device = AccelDevice(tree: tree, backend: backend, budget: budget, status: { "driver status\n" })

    device.install()
    thread = startThread {
      let s = self
      try? s.dispatcher.run()
    }
  }

  func connect() throws -> Client {
    let ends = try Channel.create()
    try tree.serve(ends.b)
    return Client(channel: ends.a)
  }

  func end() {
    guard !stopped else { return }
    stopped = true
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
}

final class Buf: @unchecked Sendable {
  let vmo: Handle
  let map: Mapping
  let size: Int

  init(_ bytes: Int) throws {
    size = (bytes + 4095) & ~4095
    vmo = try VMO.create(size: size)
    map = try VMO.map(vmo, length: size)
  }

  func put(_ bytes: [UInt8]) { map.write(bytes, at: 0) }
  func get(_ count: Int) -> [UInt8] { map.read(at: 0, count: count) }
}

func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

func has(_ s: String, _ part: String) -> Bool {
  let t = Array(s.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  if p.isEmpty { return true }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

/// Waits (bounded; the bound is for a failure, not a measure) until `condition` holds.
func waitUntil(_ condition: () -> Bool) -> Bool {
  let deadline = Clock.monotonic() + 5_000_000_000
  while Clock.monotonic() < deadline {
    if condition() { return true }
    sched_yield()
  }
  return condition()
}

/// A session of a device and its ports.
final class Open: @unchecked Sendable {
  let id: Int
  var root: Client
  var ctl: Client

  init(_ h: Harness) throws {
    var root = try h.connect()
    var clone = try root.open("clone")
    let n = text(try clone.read("", offset: 0, max: 16))
    guard let id = AccelText.number(String(n.dropLast())) else { throw AccelClientError.wire }
    self.id = id
    ctl = try root.open("\(id)/ctl")
    self.root = root
  }

  func command(_ lines: String) throws { try ctl.writeText(lines) }
  func event() throws -> String { String(text(try ctl.read("", offset: 0, max: 256)).dropLast()) }
  func status() throws -> String { try root.readText("\(id)/status") }

  /// Attaches a container of `model`'s bytes at the model port and loads it.
  func load(_ model: [UInt8]) throws {
    let file = try Buf(4096)
    file.put(model)
    try AccelClient.attachModel(try root.open("\(id)/model"), vmo: file.vmo, size: model.count)
    try command("load\n")
  }

  func io(slots: Int = 8) throws -> AccelPortClient { try AccelPortClient(try root.open("\(id)/io"), slots: slots) }
}

let soft: [UInt8] = [0x53, 0x4F, 0x46, 0x54, 1, 0, 0, 0]
let soft2: [UInt8] = [0x53, 0x4F, 0x46, 0x54, 2, 0, 0, 0]
let softHold: [UInt8] = [0x53, 0x4F, 0x46, 0x54, 1, 1, 0, 0]

/// Runs the device's queued jobs on a thread of its own until `stop`, as a program's worker does.
final class Worker: @unchecked Sendable {
  let device: AccelDevice
  let stop = Locked<Bool>(false)
  var thread: pthread_t?

  init(_ device: AccelDevice) {
    self.device = device
    thread = startThread { [self] in
      while !stop.withLock({ $0 }) {
        if !device.runNext() { sched_yield() }
      }
    }
  }

  func end() {
    stop.withLock { $0 = true }
    if let thread { pthread_join(thread, nil) }
  }
}

// MARK: Pure parts

@Test func commandLinesParseToCommands() {
  #expect(AccelCommand.parse(["load"]) == .load && AccelCommand.parse(["unload"]) == .unload)
  #expect(AccelCommand.parse(["abort"]) == .abort && AccelCommand.parse(["close"]) == .close)
  #expect(AccelCommand.parse(["load", "x"]) == nil && AccelCommand.parse(["run"]) == nil && AccelCommand.parse([]) == nil)
  #expect(AccelText.lines("load\n\n  abort \r\n") == [["load"], ["abort"]])
  #expect(AccelText.number("42") == 42 && AccelText.number("4x") == nil && AccelText.number("") == nil)
  #expect(AccelText.field("a 1\nb two words\n", "b") == "two words" && AccelText.field("a 1\n", "c") == nil)
}

@Test func slotsRoundTripThroughTheirBytes() {
  let job = SubmitJob(tag: 0x1122_3344_5566_7788, inputs: [3, 4], outputs: [9])
  let bytes = job.bytes
  #expect(bytes.count == 64 && bytes[8] == 0x88 && bytes[15] == 0x11)
  let back = SubmitJob(bytes: bytes)
  #expect(back.tag == job.tag && back.inputs == [3, 4, AccelRing.none, AccelRing.none] && back.outputs == [9, AccelRing.none, AccelRing.none, AccelRing.none])
  let done = JobCompletion(tag: 5, status: -1, microseconds: 2300, fence: 11, job: 7)
  #expect(JobCompletion(bytes: done.bytes) == done)
  var other = done.bytes
  other[0] = 2
  #expect(JobCompletion(bytes: other) == nil)
}

@Test func theBudgetRefusesWhatIsOverItsLimit() {
  let a = AccelBudget(limit: 100)
  #expect(a.charge(60) && a.charge(40) && !a.charge(1))
  #expect(a.charged == 100 && a.refusals == 1)
  a.release(60)
  #expect(a.charge(60) && !a.charge(-1))
}

// MARK: The files

@Test func aDeviceHasItsFilesAndSessionsMakeDirectories() throws {
  let h = try Harness()
  defer { h.end() }
  var root = try h.connect()
  var names: [String] = []
  for e in try root.list() { names.append(e.name) }
  #expect(names.sorted() == ["caps", "clone", "status"])
  let caps = try root.readText("caps")
  #expect(has(caps, "device soft\n") && has(caps, "target S1\n") && has(caps, "cores 2\n") && has(caps, "kind vxm soft S1\n"))
  let s = try Open(h)
  #expect(s.id == 0)
  var inside: [String] = []
  for e in try root.list("0") { inside.append(e.name) }
  #expect(inside.sorted() == ["ctl", "io", "model", "status"])
  let second = try Open(h)
  #expect(second.id == 1)
  let status = try root.readText("status")
  #expect(has(status, "driver status\n") && has(status, "class sessions 2 clones 2 refused 0\n") && has(status, "budget name=accel.copies value=0 unit=bytes limit=0\n"))
  try s.command("close\n")
  #expect(waitUntil { (try? root.readText("status")).map { has($0, "class sessions 1 ") } ?? false })
  var left: [String] = []
  for e in try root.list() { left.append(e.name) }
  #expect(left.sorted() == ["1", "caps", "clone", "status"])
}

// MARK: Loading

@Test func aModelAttachedAtItsPortIsLoadedAndItsTensorsAreListed() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  let before = try s.status()
  #expect(has(before, "state empty\n") && has(before, "model -\n"))
  try s.load(soft)
  #expect(try s.event() == "loaded 1 1")
  let status = try s.status()
  #expect(has(status, "state loaded\n") && has(status, "model soft S1 bytes 8192\n"))
  #expect(has(status, "input 0 s8 64 scale-bits 1065353216 zero-point 0\n") && has(status, "output 0 u8 16 "))
  #expect(has(status, "budget name=accel.soft.model_load_ms value=3 unit=ms limit=5000\n"))
  // The budget holds the session and the model.
  #expect(h.device.account.charged == 64 * 1024 + 8192)
  // A second load, with the model there, is refused.
  #expect(throws: (any Error).self) { try s.command("load\n") }
}

@Test func aContainerTheBackendRefusesLeavesTheSessionEmptyAndSaysWhy() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  #expect(throws: (any Error).self) { try s.load([0x4A, 0x55, 0x4E, 0x4B, 0, 0, 0, 0]) }
  #expect(try s.event() == "error 2 not a soft model")
  #expect(has(try s.status(), "state empty\n"))
  #expect(h.device.account.charged == 64 * 1024)
  // The refused container is let go: there is nothing to load until another is attached, and then it loads.
  #expect(throws: (any Error).self) { try s.command("load\n") }
  #expect(throws: (any Error).self) { try s.command("load now\n") }
  #expect(throws: (any Error).self) { try s.command("\n") }
  try s.load(soft)
  #expect(try s.event() == "loaded 1 1")
}

@Test func loadWithNoContainerAttachedIsRefused() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  #expect(throws: (any Error).self) { try s.command("load\n") }
  #expect(throws: (any Error).self) { try s.command("unload\n") }
}

@Test func unloadFreesTheModelsMemoryAndTheSessionTakesAnother() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  try s.load(soft)
  _ = try s.event()
  try s.command("unload\n")
  #expect(try s.event() == "unloaded")
  #expect(h.device.account.charged == 64 * 1024 && h.backend.released == 1)
  try s.load(soft2)
  #expect(try s.event() == "loaded 2 1")
}

// MARK: Jobs

/// A loaded session with a ring pair, a timeline, and `ins` input buffers and `outs` output buffers registered.
final class Rig: @unchecked Sendable {
  var open: Open
  var io: AccelPortClient
  var inputs: [Buf] = []
  var outputs: [Buf] = []

  init(_ h: Harness, model: [UInt8] = soft, ins: Int = 2, outs: Int = 2, slots: Int = 8) throws {
    let s = try Open(h)
    try s.load(model)
    var io = try s.io(slots: slots)
    try io.attachTimeline()
    var a: [Buf] = [], b: [Buf] = []
    for _ in 0..<ins {
      let buf = try Buf(4096)
      _ = try io.register(buf.vmo)
      a.append(buf)
    }
    for _ in 0..<outs {
      let buf = try Buf(4096)
      _ = try io.register(buf.vmo)
      b.append(buf)
    }
    open = s
    self.io = io
    inputs = a
    outputs = b
  }

  /// Job `n` uses input buffer `n` and output buffer `n`.
  func submit(_ n: Int, tag: UInt64) {
    inputs[n].put((0..<64).map { UInt8(($0 + n * 10) & 0xFF) })
    _ = io.submit(SubmitJob(tag: tag, inputs: [UInt32(n)], outputs: [UInt32(inputs.count + n)]))
  }
}

@Test func aJobRunsOnTheBuffersItNamesAndIsAnsweredWithAFence() throws {
  let h = try Harness()
  defer { h.end() }
  let worker = Worker(h.device)
  defer { worker.end() }
  var r = try Rig(h)
  r.submit(0, tag: 77)
  let done = try r.io.reap(wait: true)
  #expect(done.count == 1 && done[0].tag == 77 && done[0].status == 0 && done[0].fence == 1 && done[0].job == 1)
  #expect(done[0].microseconds == 42)
  #expect(r.outputs[0].get(16) == (0..<16).map { UInt8($0 + 1) })
  #expect(r.outputs[1].get(16) == [UInt8](repeating: 0, count: 16))
  try r.io.waitTimeline(1)
  #expect(r.io.timelineValue() == 1)
  // The buffers are the client's again: a second job on the same ones.
  r.submit(0, tag: 78)
  let again = try r.io.reap(wait: true)
  #expect(again[0].tag == 78 && again[0].fence == 2 && again[0].job == 2)
  let status = try r.open.status()
  #expect(has(status, "submitted 2 completed 2 refused 0\n") && has(status, "timeline 2\ncopies 0\n"))
  #expect(has(status, "budget name=accel.soft.model_run_us value=42 unit=us limit=5000000\n"))
  #expect(h.backend.runs == 2)
}

@Test func jobsQueuedTogetherRunInOrderAndEachIsAnswered() throws {
  let h = try Harness()
  defer { h.end() }
  var r = try Rig(h)
  // No worker yet: the jobs wait in the queue.
  r.submit(0, tag: 1)
  r.submit(1, tag: 2)
  #expect(waitUntil { has((try? r.open.status()) ?? "", "queued 2 running 0") })
  #expect(h.backend.runs == 0)
  let worker = Worker(h.device)
  defer { worker.end() }
  var tags: [UInt64] = []
  var jobs: [UInt64] = []
  while tags.count < 2 {
    for c in try r.io.reap(wait: true) {
      tags.append(c.tag)
      jobs.append(c.job)
    }
  }
  #expect(tags == [1, 2] && jobs == [1, 2])
  #expect(r.outputs[1].get(16) == (0..<16).map { UInt8($0 + 11) })
}

@Test func aModelOfTwoInputsNeedsABufferForEach() throws {
  let h = try Harness()
  defer { h.end() }
  let worker = Worker(h.device)
  defer { worker.end() }
  var r = try Rig(h, model: soft2, ins: 2, outs: 1)
  r.inputs[0].put([UInt8](repeating: 7, count: 64))
  _ = r.io.submit(SubmitJob(tag: 1, inputs: [0], outputs: [2]))
  var done = try r.io.reap(wait: true)
  #expect(done[0].status == AccelCode.badSlot)
  _ = r.io.submit(SubmitJob(tag: 2, inputs: [0, 1], outputs: [2]))
  done = try r.io.reap(wait: true)
  #expect(done[0].tag == 2 && done[0].status == 0)
  #expect(r.outputs[0].get(16) == [UInt8](repeating: 8, count: 16))
}

@Test func aJobTheHostRefusesIsAnsweredWithTheReasonAndRunsNothing() throws {
  let h = try Harness()
  defer { h.end() }
  let worker = Worker(h.device)
  defer { worker.end() }
  let r = try Rig(h, ins: 1, outs: 1)
  // A buffer outside the pool, one named as an input and an output, a slot that isn't a job, one with a flag.
  let cases: [SubmitJob] = [
    SubmitJob(tag: 1, inputs: [5], outputs: [1]),
    SubmitJob(tag: 2, inputs: [0], outputs: [0]),
    SubmitJob(kind: 9, tag: 3, inputs: [0], outputs: [1]),
    SubmitJob(flags: 1, tag: 4, inputs: [0], outputs: [1]),
    SubmitJob(tag: 5, inputs: [0], outputs: [AccelRing.none]),
  ]
  for c in cases {
    _ = r.io.submit(c)
    let done = try r.io.reap(wait: true)
    #expect(done.count == 1 && done[0].tag == c.tag && done[0].status == AccelCode.badSlot, "tag \(c.tag)")
  }
  #expect(h.backend.runs == 0)
  let status = try r.open.status()
  #expect(has(status, "refused 5\n") && has(status, "held 0 "))
  // And what the session said of the first.
  #expect(try r.open.event() == "loaded 1 1")
  #expect(has(try r.open.event(), "error 1 job 1: buffer 5 is not in the pool"))
}

@Test func aBufferSmallerThanItsTensorIsRefused() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  // A model whose input is 8192 bytes, and buffers of one page.
  try s.load([0x53, 0x4F, 0x46, 0x54, 1, 0, 1, 0])
  var io = try s.io()
  let page = try Buf(4096), pages = try Buf(8192), out = try Buf(4096)
  #expect(try io.register(page.vmo) == 0 && (try io.register(pages.vmo)) == 1 && (try io.register(out.vmo)) == 2)
  _ = io.submit(SubmitJob(tag: 1, inputs: [0], outputs: [2]))
  var done = try io.reap(wait: true)
  #expect(done[0].tag == 1 && done[0].status == AccelCode.badSlot)
  _ = io.submit(SubmitJob(tag: 2, inputs: [1], outputs: [2]))
  let worker = Worker(h.device)
  defer { worker.end() }
  done = try io.reap(wait: true)
  #expect(done[0].tag == 2 && done[0].status == 0)
}

@Test func aJobOnASessionWithNoModelIsRefused() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  var io = try s.io()
  let b = try Buf(4096)
  _ = try io.register(b.vmo)
  _ = io.submit(SubmitJob(tag: 3, inputs: [0], outputs: [0]))
  let done = try io.reap(wait: true)
  #expect(done[0].status == AccelCode.badSlot && done[0].tag == 3)
}

@Test func sessionsAreIsolated() throws {
  let h = try Harness()
  defer { h.end() }
  let worker = Worker(h.device)
  defer { worker.end() }
  var a = try Rig(h, ins: 1, outs: 1)
  var b = try Rig(h, ins: 1, outs: 1)
  a.submit(0, tag: 1)
  b.inputs[0].put([UInt8](repeating: 100, count: 64))
  _ = b.io.submit(SubmitJob(tag: 2, inputs: [0], outputs: [1]))
  #expect(try a.io.reap(wait: true)[0].tag == 1)
  #expect(try b.io.reap(wait: true)[0].tag == 2)
  #expect(a.outputs[0].get(4) == [1, 2, 3, 4] && b.outputs[0].get(4) == [101, 101, 101, 101])
  // A's buffer numbers mean nothing in B's pool.
  var small = try Rig(h, ins: 1, outs: 1)
  _ = small.io.submit(SubmitJob(tag: 9, inputs: [0], outputs: [3]))
  #expect(try small.io.reap(wait: true)[0].status == AccelCode.badSlot)
}

// MARK: Abort and close

@Test func abortEndsTheRunningJobAndAnswersTheQueuedOnesAborted() throws {
  let h = try Harness()
  defer { h.end() }
  var r = try Rig(h, model: softHold, ins: 2, outs: 2)
  _ = try r.open.event()
  r.submit(0, tag: 1)
  r.submit(1, tag: 2)
  let worker = Worker(h.device)
  defer { worker.end() }
  #expect(waitUntil { has((try? r.open.status()) ?? "", "queued 1 running 1") })
  // Unload while a job runs is refused.
  #expect(throws: (any Error).self) { try r.open.command("unload\n") }
  try r.open.command("abort\n")
  var got: [UInt64: Int32] = [:]
  while got.count < 2 {
    for c in try r.io.reap(wait: true) { got[c.tag] = c.status }
  }
  #expect(got[1] == AccelCode.aborted && got[2] == AccelCode.aborted)
  #expect(waitUntil { has((try? r.open.status()) ?? "", "queued 0 running 0 failed 0 aborted 2") })
  #expect(has(try r.open.status(), "held 0 "))
  // No fence for a job that did not end well.
  #expect(r.io.timelineValue() == 0)
}

@Test func closingWhileAJobRunsReleasesEverythingOnceItEnds() throws {
  let h = try Harness()
  defer { h.end() }
  var r = try Rig(h, model: softHold, ins: 1, outs: 1)
  r.submit(0, tag: 1)
  let worker = Worker(h.device)
  defer { worker.end() }
  #expect(waitUntil { has((try? r.open.status()) ?? "", "queued 0 running 1") })
  #expect(h.backend.pinned == 2)
  try r.open.command("close\n")
  #expect(waitUntil { h.backend.pinned == 0 && h.backend.released == 1 && h.device.account.charged == 0 })
}

@Test func closingReleasesTheBuffersTheModelAndTheBudget() throws {
  let h = try Harness()
  defer { h.end() }
  let r = try Rig(h, ins: 2, outs: 2)
  #expect(h.backend.pinned == 4 && h.device.account.charged == 64 * 1024 + 8192 + 4 * 4096)
  try r.open.command("close\n")
  #expect(h.backend.pinned == 0 && h.backend.released == 1 && h.device.account.charged == 0)
  // The session's directory is gone, and a command on a held channel is refused.
  #expect(throws: (any Error).self) { try r.open.command("load\n") }
}

// MARK: The budget

@Test func theBudgetBoundsSessionsModelsAndBuffers() throws {
  // The session, the model and one page of buffer fit; a second session does not.
  let h = try Harness(budget: 64 * 1024 + 8192 + 4096)
  defer { h.end() }
  let s = try Open(h)
  try s.load(soft)
  var io = try s.io()
  _ = try io.register(try Buf(4096).vmo)
  #expect(throws: (any Error).self) { _ = try io.register(try Buf(4096).vmo) }
  #expect(throws: (any Error).self) { _ = try Open(h) }
  var root = try h.connect()
  let status = try root.readText("status")
  #expect(has(status, "memory 77824 of 77824 session 65536 refused 2\n"))
  #expect(h.backend.pinned == 1)
}

@Test func aModelTheBudgetCannotHoldIsReleasedAndRefused() throws {
  let h = try Harness(budget: 64 * 1024 + 100)
  defer { h.end() }
  let s = try Open(h)
  #expect(throws: (any Error).self) { try s.load(soft) }
  #expect(h.backend.released == 1)
  #expect(has(try s.status(), "state empty\n"))
}

@Test func aBufferTheDeviceCannotReachIsRefusedAndNotCharged() throws {
  let h = try Harness()
  defer { h.end() }
  let s = try Open(h)
  try s.load(soft)
  var io = try s.io()
  h.backend.refusePins = true
  let before = h.device.account.charged
  #expect(throws: (any Error).self) { _ = try io.register(try Buf(4096).vmo) }
  #expect(h.device.account.charged == before && h.backend.pinned == 0)
}
