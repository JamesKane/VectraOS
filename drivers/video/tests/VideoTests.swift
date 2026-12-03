// SPDX-License-Identifier: BSD-3-Clause

// The video class (D207) over its software codec and over the engine's host:
// the files and what `clone` makes, ctl and its events, a decoder's flow
// (frames with their descriptors and fences, a sequence change's flush,
// reallocation and requeue, end of stream, a bitstream it can't read), an
// encoder's, the ownership of buffers, the memory budget, the isolation of
// sessions, the engine's refusals and its session slots.

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import HostSystem
import IPC
import Node
import Sys
import Testing
import VideoClass

typealias Client = NodeIPC.NodeClient

// MARK: A service and its clients

/// A device served on its own thread.
final class Harness: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  let device: VideoDevice
  var thread: pthread_t?
  var stopped = false

  init(_ spec: VideoDeviceSpec, status: @escaping @Sendable () -> String = { "" }) throws {
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
    device = VideoDevice(tree: tree, spec: spec, status: status)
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

  /// Stops the dispatcher, and closes every channel it served.
  func end() {
    guard !stopped else { return }
    stopped = true
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
}

/// A VMO and its mapping, which a test fills and reads.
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

/// What a session's status says after `key `, up to the end of the line.
func field(_ status: String, _ key: String) -> String? {
  for line in status.split(whereSeparator: \.isNewline) {
    let l = String(line)
    if l.hasPrefix(key + " ") { return String(l.dropFirst(key.count + 1)) }
  }
  return nil
}

/// A client at the class's root.
final class Session: @unchecked Sendable {
  let id: Int
  var root: Client
  var ctl: Client

  /// `clone`, then the session's ctl, opened before anything happens to it.
  init(_ h: Harness) throws {
    var root = try h.connect()
    var clone = try root.open("clone")
    let n = text(try clone.read("", offset: 0, max: 16))
    guard let id = VideoText.number(String(n.dropLast())) else { throw VideoClientError.wire }
    self.id = id
    ctl = try root.open("\(id)/ctl")
    self.root = root
  }

  func command(_ lines: String) throws { try ctl.writeText(lines) }

  /// The next event line, waiting for it.
  func event() throws -> String { String(text(try ctl.read("", offset: 0, max: 256)).dropLast()) }

  func status() throws -> String { try root.readText("\(id)/status") }

  func port(_ role: String, slots: Int = 8) throws -> VideoPortClient {
    try VideoPortClient(try root.open("\(id)/\(role)"), slots: slots)
  }
}

// MARK: The test codec's streams

/// A stream of a `w` by `h` picture whose rows are each `value(row)`.
func stream(_ w: Int, _ h: Int, maxRun: Int = 255, value: (Int) -> UInt8) -> [UInt8] {
  var out: [UInt8] = [0x56, 0x58, 0x52, 0x31, UInt8(w & 255), UInt8(w >> 8), UInt8(h & 255), UInt8(h >> 8)]
  for row in 0..<h {
    var left = w
    while left > 0 {
      let run = min(left, maxRun)
      out += [UInt8(run), value(row)]
      left -= run
    }
  }
  return out
}

/// The NV12 frame such a stream decodes to.
func frame(_ w: Int, _ h: Int, value: (Int) -> UInt8) -> [UInt8] {
  var out: [UInt8] = []
  for row in 0..<h { out += [UInt8](repeating: value(row), count: w) }
  return out + [UInt8](repeating: 0x80, count: w * h / 2)
}

func rows(_ row: Int) -> UInt8 { UInt8(truncatingIfNeeded: row &* 5 &+ 3) }

/// A decoder session with its ports, the pools registered and a timeline.
struct Decoder: ~Copyable {
  var session: Session
  var input: VideoPortClient
  var output: VideoPortClient
  var bitstreams: [Buf] = []
  var frames: [Buf] = []

  init(_ h: Harness, bitstreamBuffers: Int = 3) throws {
    let s = try Session(h)
    try s.command("codec vxrle dec\n")
    var inPort = try s.port("in")
    var outPort = try s.port("out")
    try outPort.attachTimeline()
    var buffers: [Buf] = []
    for _ in 0..<bitstreamBuffers {
      let b = try Buf(4096)
      _ = try inPort.register(b.vmo, size: b.size)
      buffers.append(b)
    }
    input = inPort
    output = outPort
    bitstreams = buffers
    session = s
  }

  /// Registers `n` frame buffers of `bytes` each.
  mutating func registerFrames(_ n: Int, bytes: Int) throws {
    for _ in 0..<n {
      let b = try Buf(bytes)
      _ = try output.register(b.vmo, size: b.size)
      frames.append(b)
    }
  }

  /// Puts `data` in bitstream buffer `index` and submits it.
  mutating func send(_ index: Int, _ data: [UInt8], tag: UInt64, flags: UInt32 = 0) {
    bitstreams[index].put(data)
    _ = input.submit(SubmitSlot(flags: flags, tag: tag, buffer: UInt32(index), length: UInt32(data.count)))
  }

  mutating func offerFrame(_ index: Int) { _ = output.submit(SubmitSlot(buffer: UInt32(index))) }
}

// MARK: Pure parts

@Test func commandLinesParseToCommands() {
  #expect(VideoCommand.parse(["codec", "h264", "dec"]) == .codec("h264", .decode))
  #expect(VideoCommand.parse(["codec", "h264", "enc"]) == .codec("h264", .encode))
  #expect(VideoCommand.parse(["codec", "h264"]) == nil)
  #expect(VideoCommand.parse(["format", "afbc-nv12"]) == .format(.afbcNV12))
  #expect(VideoCommand.parse(["size", "1920", "1080"]) == .size(1920, 1080))
  #expect(VideoCommand.parse(["size", "0", "1080"]) == nil)
  #expect(VideoCommand.parse(["option", "gop", "30"]) == .option("gop", "30"))
  #expect(VideoCommand.parse(["flush", "in"]) == .flushIn)
  #expect(VideoCommand.parse(["flush", "out"]) == .flushOut)
  #expect(VideoCommand.parse(["flush", "up"]) == nil)
  #expect(VideoCommand.parse(["start", "now"]) == nil)
  #expect(VideoText.lines("start\n\n  size  64\t48 \r\n") == [["start"], ["size", "64", "48"]])
}

@Test func slotsRoundTripThroughTheirBytes() {
  let submit = SubmitSlot(kind: 1, flags: 5, tag: 0x1122_3344_5566_7788, buffer: 7, parameter: 9, offset: 16, length: 4096,
                          value: 99)
  var bytes = submit.bytes
  #expect(bytes.count == 64 && bytes[8] == 0x88 && bytes[15] == 0x11 && bytes[63] == 0)
  #expect(SubmitSlot(bytes: bytes) == submit)
  let d = FrameDescriptor.packed(.nv12, width: 64, height: 48)!
  let done = Completion(flags: VideoFlags.endOfFrame | VideoFlags.sync, tag: 5, buffer: 2, status: 0, offset: 0,
                        length: 4608, fence: 11, frame: d)
  #expect(Completion(bytes: done.bytes) == done)
  let plain = Completion(flags: VideoFlags.rejected, tag: 1, buffer: 0, status: VideoError.corrupt)
  #expect(Completion(bytes: plain.bytes) == plain && plain.bytes[20] == 2)
  // A parameter slot is not a completion.
  bytes[0] = 2
  #expect(Completion(bytes: bytes) == nil)
}

@Test func framesAreSizedAndDescribed() {
  #expect(FrameFormat.nv12.frameBytes(width: 64, height: 48) == 4608)
  #expect(FrameFormat.p010.frameBytes(width: 64, height: 48) == 9216)
  #expect(FrameFormat.afbcNV12.frameBytes(width: 64, height: 48) == nil)
  #expect(FrameFormat.nv12.frameBytes(width: 63, height: 48) == nil)
  let d = FrameDescriptor.packed(.p010, width: 1920, height: 1080)!
  #expect(d.stride0 == 3840 && d.offset1 == 3840 * 1080 && d.allocatedHeight == 1080)
  #expect(FrameFormat.named("afbc-nv12") == .afbcNV12 && FrameFormat.named("yuyv") == nil)
}

@Test func theTestCodecEncodesAndDecodesInPlace() throws {
  let engine = TestCodecEngine()
  #expect(engine.accepts(option: "max-run", value: "4"))
  #expect(!engine.accepts(option: "max-run", value: "0") && !engine.accepts(option: "gop", value: "4"))
  let w = 16, h = 8
  let config = EngineConfig(codec: "vxrle", direction: .encode, format: .nv12, width: w, height: h,
                            options: [EngineOption(name: "max-run", value: "5")])
  guard case .ok(let bytes) = engine.open(config) else { Issue.record("refused"); return }
  #expect(bytes > 0)
  var input = frame(w, h, value: rows)
  var coded = [UInt8](repeating: 0, count: 1024)
  let unit = try coded.withUnsafeMutableBytes { out in
    try input.withUnsafeBytes { try unsafe engine.encode($0, into: out, config: config) }
  }
  #expect(unit.keyFrame)
  // 16 luma bytes a row in runs of at most 5: 5 5 5 1, four pairs.
  #expect(unit.length == 8 + h * 4 * 2)
  let decoder = TestCodecEngine()
  var seq: SequenceInfo?
  coded.withUnsafeBytes {
    if case .sequence(let s) = unsafe decoder.probe(UnsafeRawBufferPointer(rebasing: $0[..<unit.length])) { seq = s }
  }
  #expect(seq == SequenceInfo(width: w, height: h, format: .nv12, buffers: 2, frameBytes: 192))
  var out = [UInt8](repeating: 0, count: 192)
  let decoded = try out.withUnsafeMutableBytes { o in
    try coded.withUnsafeBytes { try unsafe decoder.decode(UnsafeRawBufferPointer(rebasing: $0[..<unit.length]), into: o, sequence: seq!) }
  }
  #expect(decoded.length == 192 && out == input)
  input[0] = 1
  #expect(out != input)
}

@Test func theTestCodecRefusesWhatItCannotRead() {
  let engine = TestCodecEngine()
  var junk: [UInt8] = Array("not a stream at all".utf8)
  junk.withUnsafeBytes {
    guard case .corrupt = unsafe engine.probe($0) else { Issue.record("read junk"); return }
  }
  var odd = stream(7, 8) { _ in 1 }
  odd.withUnsafeBytes {
    guard case .corrupt = unsafe engine.probe($0) else { Issue.record("read an odd width"); return }
  }
  var config: [UInt8] = Array("VXRCparameters".utf8)
  config.withUnsafeBytes {
    guard case .config = unsafe engine.probe($0) else { Issue.record("config not seen"); return }
  }
  let encoder = EngineConfig(codec: "vxrle", direction: .encode, format: .p010, width: 16, height: 8, options: [])
  guard case .refused = engine.open(encoder) else { Issue.record("took p010"); return }
}

@Test func lsidsAreGivenLowestFirstAndReturned() {
  var map = LSIDMap(count: 2)
  #expect(map.assign(10) == 0 && map.assign(11) == 1 && map.assign(12) == nil)
  map.release(10)
  #expect(map.assign(13) == 0 && map.slot(of: 11) == 1 && map.slot(of: 12) == nil)
  map.release(99)
  #expect(map.slot(of: 13) == 0)
}

@Test func anAccountRefusesWhatIsOverItsLimit() {
  let a = ClientAccount(limit: 100)
  #expect(a.charge(60) && a.charge(40) && !a.charge(1))
  #expect(a.charged == 100 && a.refusals == 1)
  a.release(60)
  #expect(a.charge(60) && !a.charge(-1))
}

@Test func firmwareImagesNameTheirCodecsAndDirections() {
  #expect(VideoCatalog.parseImage("h264dec")?.codec == "h264" && VideoCatalog.parseImage("h264dec")?.direction == .decode)
  #expect(VideoCatalog.parseImage("vp9enc")?.direction == .encode)
  #expect(VideoCatalog.parseImage("avs2dec")?.codec == "avs2")
  #expect(VideoCatalog.parseImage("dec") == nil && VideoCatalog.parseImage("h264") == nil)
}

// MARK: The files

@Test func aDeviceHasItsFilesAndSessionsMakeDirectories() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var root = try h.connect()
  var names: [String] = []
  for e in try root.list() { names.append(e.name) }
  #expect(names.sorted() == ["caps", "clone", "status"])
  let caps = try root.readText("caps")
  #expect(has(caps, "device soft\n") && has(caps, "codec vxrle dec formats nv12 profiles - levels - max 4096x4096\n"))
  #expect(has(caps, "codec vxrle enc formats nv12"))
  var s = try Session(h)
  #expect(s.id == 0)
  var inside: [String] = []
  for e in try root.list("0") { inside.append(e.name) }
  #expect(inside.sorted() == ["ctl", "in", "out", "status"])
  var second = try Session(h)
  #expect(second.id == 1)
  #expect(has(try s.status(), "session 0\nstate configuring\n"))
  #expect(has(try second.status(), "session 1\n"))
  #expect(has(try root.readText("caps"), "sessions 2\n"))
  // A session's name is not reused while it lives, and its directory goes with `close`.
  try s.command("close\n")
  var after: [String] = []
  for e in try root.list() { after.append(e.name) }
  #expect(after.sorted() == ["1", "caps", "clone", "status"])
  var third = try Session(h)
  #expect(third.id == 2)
}

@Test func ctlTakesOnlyWhatItKnowsAtTheTimeItKnowsIt() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var s = try Session(h)
  var failed: [NodeError?] = []
  func failure(_ lines: String, _ s: inout Session) -> NodeError? {
    do throws(Client.Failure) { try s.ctl.writeText(lines) } catch {
      if case .remote(let e) = error { return e }
    }
    return nil
  }
  failed.append(failure("frobnicate\n", &s))  // not a command
  failed.append(failure("codec h265 dec\n", &s))  // not a codec of this device
  failed.append(failure("option max-run 4\n", &s))  // before a codec
  failed.append(failure("start\n", &s))  // before a codec
  #expect(failed == [.invalid, .unsupported, .invalid, .invalid])
  try s.command("codec vxrle enc\nformat nv12\nsize 16 8\noption max-run 4\n")
  #expect(failure("option gop 3\n", &s) == .invalid)
  #expect(failure("option max-run 400\n", &s) == .invalid)
  let status = try s.status()
  #expect(has(status, "codec vxrle enc\nformat nv12\nsize 16 8\noption max-run 4\n"))
  #expect(failure("start\n", &s) == .invalid)  // no rings yet
  #expect(failure("flush in\n", &s) == .denied && failure("reuse\n", &s) == .invalid)
}

// MARK: A decoder

@Test(.timeLimit(.minutes(1))) func aDecoderReturnsFramesWithTheirDescriptorsAndFences() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.session.command("start\n")
  d.send(0, stream(64, 48, value: rows), tag: 77)
  // The first sequence: the decoder asks for two frame buffers of 4608 bytes.
  #expect(try d.session.event() == "sequence 64 48 nv12 2")
  var st = try d.session.status()
  #expect(has(st, "state awaiting\n") && has(st, "pending 64 48 nv12 2 4608\n"))
  try d.registerFrames(2, bytes: 4608)
  st = try d.session.status()
  #expect(has(st, "state running\n") && has(st, "sequence 64 48 nv12 2 4608\n"))
  d.offerFrame(0)
  let done = try d.output.reap(wait: true)
  #expect(done.count == 1)
  let c = done[0]
  #expect(c.buffer == 0 && c.tag == 77 && c.status == 0 && c.length == 4608)
  #expect(c.flags & VideoFlags.endOfFrame != 0 && c.flags & VideoFlags.sync != 0 && c.flags & VideoFlags.rejected == 0)
  #expect(c.frame == FrameDescriptor.packed(.nv12, width: 64, height: 48))
  #expect(c.fence == 1)
  // The fence is the timeline: it has risen by then, and the pixels are in the client's own buffer.
  try d.output.waitTimeline(c.fence)
  #expect(d.output.timelineValue() == 1)
  #expect(d.frames[0].get(4608) == frame(64, 48, value: rows))
  // The bitstream buffer came back, consumed, with its tag.
  let back = try d.input.reap(wait: true)
  #expect(back.count == 1 && back[0].buffer == 0 && back[0].tag == 77 && back[0].status == 0)
  // Frames go on: two more, in order, with rising fences.
  d.send(1, stream(64, 48) { _ in 9 }, tag: 78)
  d.send(2, stream(64, 48) { _ in 10 }, tag: 79)
  d.offerFrame(1)
  d.offerFrame(0)
  var frames: [Completion] = []
  while frames.count < 2 { frames += try d.output.reap(wait: true) }
  #expect(frames.map { $0.tag } == [78, 79] && frames.map { $0.fence } == [2, 3])
  #expect(frames.map { $0.buffer } == [1, 0])
  #expect(d.frames[1].get(4) == [9, 9, 9, 9] && d.frames[0].get(4) == [10, 10, 10, 10])
  let status = try d.session.status()
  #expect(has(status, "frames 3 ") && has(status, "sequences 1 errors 0") && has(status, "timeline 3\ncopies 0\n"))
}

@Test(.timeLimit(.minutes(1))) func aSequenceChangeFlushesReallocatesAndRequeues() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  // A pool of the right size is there before the stream is: `reuse` answers the first sequence.
  try d.registerFrames(3, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, stream(64, 48, value: rows), tag: 1)
  #expect(try d.session.event() == "sequence 64 48 nv12 2")
  // Registering more doesn't answer it: the pool the event found stays until it is flushed.
  try d.registerFrames(1, bytes: 4608)
  #expect(has(try d.session.status(), "state awaiting\n"))
  try d.session.command("reuse\n")
  d.offerFrame(0)
  d.offerFrame(1)
  #expect(try d.output.reap(wait: true).first?.tag == 1)
  // The stream changes size: the input waits, with the frame buffer the host holds.
  d.send(1, stream(32, 24, value: rows), tag: 2)
  #expect(try d.session.event() == "sequence 32 24 nv12 2")
  var status = try d.session.status()
  #expect(has(status, "state awaiting\n") && has(status, "in rings 8 8 pool 3 held 1 "))
  #expect(has(status, "out rings 8 8 pool 4 held 1 "))
  // Flush the output: its held buffer comes back unused, and the pool is gone.
  try d.session.command("flush out\n")
  let flushed = try d.output.reap(wait: true)
  #expect(flushed.count == 1 && flushed[0].buffer == 1 && flushed[0].flags & VideoFlags.rejected != 0 && flushed[0].length == 0)
  #expect(has(try d.session.status(), "out rings 8 8 pool 0 held 0 "))
  // One buffer isn't the two the decoder asks for, so it doesn't answer; the second does, and the decoder goes on.
  d.frames = []
  try d.registerFrames(1, bytes: 4096)
  #expect(has(try d.session.status(), "state awaiting\n"))
  try d.registerFrames(1, bytes: 4096)
  #expect(has(try d.session.status(), "state running\n"))
  d.offerFrame(0)
  let second = try d.output.reap(wait: true)
  #expect(second.count == 1 && second[0].tag == 2)
  #expect(second[0].frame == FrameDescriptor.packed(.nv12, width: 32, height: 24) && second[0].length == 1152)
  #expect(d.frames[0].get(1152) == frame(32, 24, value: rows))
  status = try d.session.status()
  #expect(has(status, "sequences 2 errors 0") && has(status, "frames 2 "))
  // Flushing the input forgets the stream: the same picture is a sequence again.
  try d.session.command("flush in\n")
  d.send(0, stream(32, 24) { _ in 4 }, tag: 3)
  #expect(try d.session.event() == "sequence 32 24 nv12 2")
}

@Test(.timeLimit(.minutes(1))) func aSequenceChangeFlushesTheInputToo() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, stream(64, 48, value: rows), tag: 1)
  #expect(try d.session.event() == "sequence 64 48 nv12 2")
  // The client gives up the held picture: its buffer comes back unused and the decoder runs on.
  try d.session.command("flush in\n")
  let back = try d.input.reap(wait: true)
  #expect(back.count == 1 && back[0].flags & VideoFlags.rejected != 0 && back[0].tag == 1)
  #expect(has(try d.session.status(), "state running\n"))
}

@Test(.timeLimit(.minutes(1))) func endOfStreamEndsTheFramesAndTellsCtl() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, stream(16, 8, value: rows), tag: 1)
  #expect(try d.session.event() == "sequence 16 8 nv12 2")
  try d.session.command("reuse\n")
  d.send(1, stream(16, 8) { _ in 2 }, tag: 2, flags: VideoFlags.endOfStream)
  d.offerFrame(0)
  d.offerFrame(1)
  var out: [Completion] = []
  while out.count < 2 { out += try d.output.reap(wait: true) }
  #expect(out[0].flags & VideoFlags.endOfStream == 0 && out[1].flags & VideoFlags.endOfStream != 0)
  #expect(try d.session.event() == "eos")
  // A bare end of stream returns the next frame buffer empty.
  d.send(2, [], tag: 3, flags: VideoFlags.endOfStream)
  d.offerFrame(0)
  let last = try d.output.reap(wait: true)
  #expect(last.count == 1 && last[0].length == 0 && last[0].flags & VideoFlags.endOfStream != 0)
  #expect(try d.session.event() == "eos")
}

@Test(.timeLimit(.minutes(1))) func aBitstreamItCannotReadComesBackRejectedWithAnError() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, Array("this is not a stream".utf8), tag: 5)
  let back = try d.input.reap(wait: true)
  #expect(back.count == 1 && back[0].tag == 5 && back[0].status == VideoError.corrupt)
  #expect(back[0].flags & VideoFlags.corrupt != 0 && back[0].flags & VideoFlags.rejected != 0)
  #expect(try d.session.event() == "error 2 not a bitstream of vxrle")
  // Truncated data of a real picture is refused the same way, and the session goes on.
  d.send(1, stream(16, 8, value: rows), tag: 6)
  #expect(try d.session.event() == "sequence 16 8 nv12 2")
  try d.session.command("reuse\n")
  var cut = stream(16, 8, value: rows)
  cut.removeLast(4)
  d.send(2, cut, tag: 7)
  d.offerFrame(0)
  d.offerFrame(1)
  var done: [Completion] = []
  while done.count < 2 { done += try d.input.reap(wait: true) }
  let decoded = try d.output.reap(wait: true)
  #expect(done.contains { $0.tag == 7 && $0.status == VideoError.corrupt })
  #expect(done.contains { $0.tag == 6 && $0.status == 0 } && decoded.count == 1 && decoded[0].tag == 6)
  #expect(has(try d.session.status(), "errors 2\n"))
}

// MARK: An encoder

@Test(.timeLimit(.minutes(1))) func anEncoderMakesBitstreamAnOptionShapes() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var coded: [[UInt8]] = []
  for maxRun in [255, 4] {
    var s = try Session(h)
    try s.command("codec vxrle enc\nformat nv12\nsize 16 8\noption max-run \(maxRun)\n")
    var input = try s.port("in")
    var output = try s.port("out")
    try output.attachTimeline()
    let f = try Buf(4096), b = try Buf(4096)
    _ = try input.register(f.vmo, size: 4096)
    _ = try output.register(b.vmo, size: 4096)
    try s.command("start\n")
    f.put(frame(16, 8) { _ in 7 })
    _ = input.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 31, buffer: 0, length: 192))
    _ = output.submit(SubmitSlot(buffer: 0))
    let done = try output.reap(wait: true)
    #expect(done.count == 1 && done[0].tag == 31 && done[0].fence == 1)
    #expect(done[0].flags & VideoFlags.sync != 0 && done[0].flags & VideoFlags.endOfStream != 0)
    #expect(try input.reap(wait: true).first?.tag == 31)
    #expect(try s.event() == "eos")
    coded.append(b.get(Int(done[0].length)))
  }
  // 128 luma bytes of 7: one run, or 32 runs of 4.
  #expect(coded[0].count == 8 + 2 && coded[1].count == 8 + 64)
  #expect(Array(coded[0][..<8]) == [0x56, 0x58, 0x52, 0x31, 16, 0, 8, 0])
  // What the encoder made, a decoder reads back as the same picture.
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, coded[1], tag: 1)
  #expect(try d.session.event() == "sequence 16 8 nv12 2")
  try d.session.command("reuse\n")
  d.offerFrame(0)
  let back = try d.output.reap(wait: true)
  #expect(back.count == 1)
  #expect(d.frames[0].get(192) == frame(16, 8) { _ in 7 })
}

@Test(.timeLimit(.minutes(1))) func anEncoderTakesParametersAndRefusesWhatWontFit() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var s = try Session(h)
  try s.command("codec vxrle enc\nsize 16 8\n")
  var input = try s.port("in")
  var output = try s.port("out")
  let f = try Buf(4096), small = try Buf(4096), big = try Buf(4096)
  _ = try input.register(f.vmo, size: 4096)
  _ = try output.register(small.vmo, size: 4096)
  _ = try output.register(big.vmo, size: 4096)
  try s.command("start\n")
  _ = input.submit(SubmitSlot(kind: VideoRing.kindParameter, parameter: 1, value: 4_000_000))
  f.put(frame(16, 8, value: rows))
  _ = input.submit(SubmitSlot(tag: 1, buffer: 0, length: 192))
  // A buffer of 12 bytes can't hold the picture's runs; it comes back rejected and the frame waits.
  _ = output.submit(SubmitSlot(buffer: 0, length: 12))
  let refused = try output.reap(wait: true)
  #expect(refused.count == 1 && refused[0].status == VideoError.tooSmall && refused[0].flags & VideoFlags.rejected != 0)
  #expect(try s.event() == "error 4 the output buffer is too small")
  _ = output.submit(SubmitSlot(buffer: 1))
  let done = try output.reap(wait: true)
  #expect(done.count == 1 && done[0].status == 0 && done[0].buffer == 1 && done[0].length > 12)
  #expect(has(try s.status(), "parameter 1 4000000\n"))
  // A frame too short for the session's size is refused.
  _ = input.submit(SubmitSlot(tag: 2, buffer: 0, length: 100))
  var short: [Completion] = []
  while !short.contains(where: { $0.tag == 2 }) { short += try input.reap(wait: true) }
  #expect(short.contains { $0.tag == 2 && $0.status == VideoError.badSlot })
}

// MARK: Ownership, budgets, isolation

@Test(.timeLimit(.minutes(1))) func theHostRefusesSlotsThatAreNotTheClientsToGive() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, stream(16, 8, value: rows), tag: 1)
  #expect(try d.session.event() == "sequence 16 8 nv12 2")
  // The buffer is the host's until it is completed: the same one again is refused, as is one not in
  // the pool, a range past its end, a parameter on a decoder, and a bad kind.
  _ = d.input.submit(SubmitSlot(tag: 2, buffer: 0, length: 8))
  _ = d.input.submit(SubmitSlot(tag: 3, buffer: 40, length: 8))
  _ = d.input.submit(SubmitSlot(tag: 4, buffer: 1, offset: 4000, length: 200))
  _ = d.input.submit(SubmitSlot(kind: VideoRing.kindParameter, parameter: 1, value: 1))
  _ = d.input.submit(SubmitSlot(kind: 9, buffer: 1, length: 8))
  for _ in 0..<5 { _ = try d.session.event() }
  let status = try d.session.status()
  #expect(has(status, "in rings 8 8 pool 3 held 1 submitted 6 completed 0 refused 5\n"))
  #expect(has(status, "errors 5\n"))
  // None of that reached the held buffer, which is still the host's: it decodes in time.
  try d.session.command("reuse\n")
  d.offerFrame(0)
  #expect(try d.output.reap(wait: true).first?.tag == 1)
}

@Test(.timeLimit(.minutes(1))) func closeGivesEverythingBackAndTakesTheDirectoryAway() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, stream(16, 8, value: rows), tag: 1)
  #expect(try d.session.event() == "sequence 16 8 nv12 2")
  // The host holds the picture, which waits for its frame pool's answer.
  try d.session.command("close\n")
  let a = try d.input.reap(wait: true)
  #expect(a.count == 1 && a[0].flags & VideoFlags.rejected != 0 && a[0].tag == 1)
  var root = try h.connect()
  var names: [String] = []
  for e in try root.list() { names.append(e.name) }
  #expect(!names.contains("0"))
  // The session is gone: no ctl to open, and its memory is the device's again.
  var gone: NodeError?
  do throws(Client.Failure) { _ = try root.open("0/ctl") } catch {
    if case .remote(let e) = error { gone = e }
  }
  #expect(gone == .notFound)
  #expect(has(try root.readText("status"), "class sessions 0 clones 1 refused 0\n"))
  #expect(has(try root.readText("status"), "memory 0 of "))
}

@Test func cloneFailsWhenTheMemoryBudgetIsSpent() throws {
  let budget = 3 * VideoCatalog.softSession + 1000
  let h = try Harness(VideoCatalog.software(budget: budget))
  defer { h.end() }
  var all: [Session] = []
  for _ in 0..<3 { all.append(try Session(h)) }
  var root = try h.connect()
  var refused: NodeError?
  do throws(Client.Failure) {
    var clone = try root.open("clone")
    _ = try clone.read("", offset: 0, max: 16)
  } catch {
    if case .remote(let e) = error { refused = e }
  }
  #expect(refused == .denied)
  let status = try root.readText("status")
  #expect(has(status, "class sessions 3 clones 3 refused 1\n") && has(status, "memory \(3 * VideoCatalog.softSession) of \(budget)"))
  // A session's close gives its memory back, and the next clone fits.
  try all[1].command("close\n")
  let again = try Session(h)
  #expect(again.id == 3)
  #expect(has(try root.readText("status"), "class sessions 3 clones 4 refused 1\n"))
}

@Test func aStartThatWouldSpendTheBudgetRefusesAndChargesNothing() throws {
  // The encoder holds two pictures' worth of state beyond its session's: 64 by 64 doesn't fit.
  let budget = VideoCatalog.softSession + 1000
  let h = try Harness(VideoCatalog.software(budget: budget))
  defer { h.end() }
  let s = try Session(h)
  try s.command("codec vxrle enc\nsize 64 64\n")
  let input = try s.port("in"), output = try s.port("out")
  _ = (input.slots, output.slots)
  var refused: NodeError?
  do throws(Client.Failure) { try s.ctl.writeText("start\n") } catch {
    if case .remote(let e) = error { refused = e }
  }
  #expect(refused == .denied)
  let st = try s.status()
  #expect(has(st, "state configuring\n") && has(st, "memory \(VideoCatalog.softSession) of \(budget)"))
  #expect(has(st, "refused the memory budget is spent\n"))
}

@Test(.timeLimit(.minutes(1))) func sessionsDoNotSeeEachOthersBuffersOrEvents() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var a = try Decoder(h), b = try Decoder(h)
  try a.registerFrames(2, bytes: 4608)
  try b.registerFrames(2, bytes: 4608)
  try a.session.command("start\n")
  try b.session.command("start\n")
  a.send(0, stream(64, 48, value: rows), tag: 100)
  b.send(0, stream(32, 24) { _ in 9 }, tag: 200)
  #expect(try a.session.event() == "sequence 64 48 nv12 2")
  #expect(try b.session.event() == "sequence 32 24 nv12 2")
  try a.session.command("reuse\n")
  a.offerFrame(0)
  let fa = try a.output.reap(wait: true)
  #expect(fa.count == 1 && fa[0].tag == 100 && fa[0].frame?.width == 64)
  // B is still waiting for its answer, and A's frame buffer isn't B's.
  let bst = try b.session.status()
  #expect(has(bst, "state awaiting\n") && has(bst, "frames 0 "))
  #expect(a.frames[0].get(4) == [3, 3, 3, 3] && b.frames[0].get(4) == [0, 0, 0, 0])
  // Closing A leaves B as it was: its answer still works.
  try a.session.command("close\n")
  try b.session.command("reuse\n")
  b.offerFrame(1)
  let fb = try b.output.reap(wait: true)
  #expect(fb.count == 1 && fb[0].tag == 200 && fb[0].frame?.width == 32 && fb[0].fence == 1)
  #expect(b.frames[1].get(4) == [9, 9, 9, 9])
}

@Test(.timeLimit(.minutes(1))) func theHostCopiesNothingBetweenTheClientAndTheCodec() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var d = try Decoder(h)
  try d.registerFrames(2, bytes: 4608)
  try d.session.command("start\n")
  d.send(0, stream(64, 48, value: rows), tag: 1)
  _ = try d.session.event()
  try d.session.command("reuse\n")
  d.offerFrame(0)
  _ = try d.output.reap(wait: true)
  var root = try h.connect()
  let dst = try d.session.status()
  #expect(has(dst, "bytes-in ") && has(dst, "copies 0\n"))
  #expect(has(try root.readText("status"), "budget name=video.copies value=0 unit=bytes limit=0\n"))
}

@Test func aPortTakesOneRingPairAndChecksWhatItIsGiven() throws {
  let h = try Harness(VideoCatalog.software())
  defer { h.end() }
  var s = try Session(h)
  var first = try s.port("in")
  var attachError: VideoClientError?
  do { _ = try s.port("in") } catch let e as VideoClientError { attachError = e } catch {}
  guard case .remote(let e)? = attachError else { Issue.record("a second pair was taken"); return }
  #expect(e == .exists)
  // A pool is at most as large as its completion ring.
  for _ in 0..<8 {
    let b = try Buf(4096)
    _ = try first.register(b.vmo, size: 4096)
  }
  var over: VideoClientError?
  let ninth = try Buf(4096)
  do throws(VideoClientError) { _ = try first.register(ninth.vmo, size: 4096) } catch { over = error }
  guard case .remote(let e2)? = over else { Issue.record("a ninth buffer was taken"); return }
  #expect(e2 == .invalid)
  #expect(has(try s.status(), "in rings 8 8 pool 8 "))
}

// MARK: The engine's host

@Test func theEnginesFilesListItsCodecsAndRefuseWhatItDoesNotDoYet() throws {
  let images = ["h264dec", "h264enc", "hevcdec", "vp9dec"]
  let h = try Harness(VideoCatalog.engine(images: images, lsids: 4, cores: 4, ready: { true }),
                      status: { "firmware booted: h264dec\n" })
  defer { h.end() }
  var root = try h.connect()
  let caps = try root.readText("caps")
  #expect(has(caps, "device vpu\ncores 4\nlsids 4\nsessions 0\n"))
  #expect(has(caps, "codec h264 dec formats nv12 p010 afbc-nv12 profiles - levels - max -\n"))
  #expect(has(caps, "codec h264 enc formats nv12 p010 profiles"))
  #expect(has(caps, "codec vp9 dec") && !has(caps, "codec vp9 enc"))
  #expect(has(try root.readText("status"), "firmware booted: h264dec\nclass sessions 0 "))
  var s = try Session(h)
  try s.command("codec h264 dec\nformat nv12\nsize 1920 1080\noption gop 30\noption nal-format 1\n")
  var unknown: NodeError?
  do throws(Client.Failure) { try s.ctl.writeText("option frobnicate 1\n") } catch {
    if case .remote(let e) = error { unknown = e }
  }
  #expect(unknown == .invalid)
  var cannot: NodeError?
  do throws(Client.Failure) { try s.ctl.writeText("codec vp9 enc\n") } catch {
    if case .remote(let e) = error { cannot = e }
  }
  #expect(cannot == .unsupported)
  var input = try s.port("in"), output = try s.port("out")
  _ = input
  _ = output
  var refused: NodeError?
  do throws(Client.Failure) { try s.ctl.writeText("start\n") } catch {
    if case .remote(let e) = error { refused = e }
  }
  #expect(refused == .unsupported)
  let status = try s.status()
  #expect(has(status, "state configuring\n") && has(status, "refused h264dec: the host doesn't run a codec on the engine yet\n"))
  #expect(has(status, "lsid 0\n"))
}

@Test func engineSessionsTakeTheEnginesSlotsAndTheNextWaitsForOne() throws {
  let h = try Harness(VideoCatalog.engine(images: ["h264dec"], lsids: 2, cores: 4, ready: { true }))
  defer { h.end() }
  var sessions: [Session] = []
  for _ in 0..<3 { sessions.append(try Session(h)) }
  let st0 = try sessions[0].status(), st1 = try sessions[1].status()
  #expect(has(st0, "lsid 0\n") && has(st1, "lsid 1\n"))
  #expect(has(try sessions[2].status(), "lsid -\n"))
  var root = try h.connect()
  #expect(has(try root.readText("status"), "lsids 2 of 2 in use\n"))
  try sessions[0].command("close\n")
  #expect(has(try root.readText("status"), "lsids 1 of 2 in use\n"))
  var fourth = try Session(h)
  #expect(has(try fourth.status(), "lsid 0\n"))
}

@Test func anEngineThatIsNotUpOpensNoSession() throws {
  let h = try Harness(VideoCatalog.engine(images: ["h264dec"], lsids: 4, cores: 4, ready: { false }))
  defer { h.end() }
  var root = try h.connect()
  var failed: NodeError?
  do throws(Client.Failure) {
    var clone = try root.open("clone")
    _ = try clone.read("", offset: 0, max: 16)
  } catch {
    if case .remote(let e) = error { failed = e }
  }
  #expect(failed == .io)
  #expect(has(try root.readText("caps"), "sessions 0\n"))
}

// MARK: An engine that works by itself

/// A model of an engine that works a session's buffers by itself, as the firmware's does: a bitstream buffer
/// submitted brings a sequence, which waits for its flush; after it, each bitstream buffer is finished with a
/// frame in the next frame buffer it holds, the frame's first byte the buffer's tag.
final class ModelEngine: FirmwareEngine, @unchecked Sendable {


  var closed = false
  var announced = false
  var answered = false
  var inputs: [(index: Int, flags: UInt32, tag: UInt64, length: Int)] = []
  var outputs: [(index: Int, buffer: PoolBuffer)] = []
  var out: [EngineEvent] = []
  var flushes: [PortRole] = []
  var discards = 0

  override var isAsynchronous: Bool { true }
  override var wantsPolling: Bool { !inputs.isEmpty }

  override func open(_ config: EngineConfig) -> EngineOpen {
    guard config.lsid != nil else { return .refused("no slot") }
    return .ok(bytes: 8192)
  }

  override func submit(_ role: PortRole, index: Int, buffer: PoolBuffer, offset: Int, length: Int, flags: UInt32, tag: UInt64) -> Bool {
    if role == .input { inputs.append((index, flags, tag, length)) } else { outputs.append((index, buffer)) }
    return true
  }

  override func poll() -> [EngineEvent] {
    if !announced, !inputs.isEmpty {
      announced = true
      out.append(.sequence(SequenceInfo(width: 64, height: 48, format: .nv12, buffers: 4, frameBytes: 4608)))
    }
    while answered, let i = inputs.first {
      if i.length == 0 {
        out.append(.inputDone(index: i.index, flags: i.flags & VideoFlags.endOfStream))
        inputs.removeFirst()
        continue
      }
      guard let o = outputs.first else { break }
      if let mapping = try? VMO.map(o.buffer.vmo, length: 4096) { mapping.write([UInt8(truncatingIfNeeded: i.tag)], at: 0) }
      out.append(.frame(index: o.index, tag: i.tag, flags: i.flags & VideoFlags.endOfStream,
                        frame: FrameDescriptor.packed(.nv12, width: 64, height: 48), length: 4608))
      out.append(.inputDone(index: i.index, flags: i.flags & VideoFlags.endOfStream))
      outputs.removeFirst()
      inputs.removeFirst()
    }
    let r = out
    out = []
    return r
  }

  override func flush(_ role: PortRole) -> Bool {
    flushes.append(role)
    if role == .output {
      outputs = []
      answered = true
    } else {
      inputs = []
    }
    return true
  }

  override func discard(_ role: PortRole) { discards += 1 }
  override func close() { closed = true }
}

/// The engines a harness made, for the test that owns it (tests run in parallel, so nothing is shared).
final class MadeEngines: @unchecked Sendable {
  let lock = Lock()
  var made: [ModelEngine] = []
  var list: [ModelEngine] { lock.withLock { made } }
}

func modelHarness() throws -> (Harness, MadeEngines) {
  let engines = MadeEngines()
  let h = try Harness(
    VideoCatalog.engine(
      images: ["h264dec"], lsids: 4, cores: 4, ready: { true },
      makeEngine: { image, ready in
        let e = ModelEngine(image: image, ready: ready)
        engines.lock.withLock { engines.made.append(e) }
        return e
      }))
  return (h, engines)
}

/// Works the engines until `done`, as the polling thread does.
func poll(_ h: Harness, until done: () -> Bool) {
  for _ in 0..<2000 {
    _ = h.device.pollEngines()
    if done() { return }
    usleep(1000)
  }
}

@Test func aSessionOfAnEngineThatWorksByItselfDecodesThroughTheClassFlow() throws {
  let (h, engines) = try modelHarness()
  defer { h.end() }
  var s = try Session(h)
  try s.command("codec h264 dec\nformat nv12\n")
  var input = try s.port("in"), output = try s.port("out")
  try output.attachTimeline()
  var bits: [Buf] = []
  for _ in 0..<4 {
    let b = try Buf(4096)
    _ = try input.register(b.vmo, size: b.size)
    bits.append(b)
  }
  try s.command("start\n")
  #expect(engines.list.count == 1)
  // The first buffer finds the sequence, and the decoder waits for a pool.
  bits[0].put([1, 2, 3])
  _ = input.submit(SubmitSlot(tag: 5, buffer: 0, length: 3))
  poll(h) { has((try? s.status()) ?? "", "state awaiting\n") }
  #expect(try s.event() == "sequence 64 48 nv12 4")
  #expect(has(try s.status(), "pending 64 48 nv12 4 4608\n"))
  // A pool that fits answers it; the engine is flushed, and goes on.
  var frames: [Buf] = []
  for _ in 0..<4 {
    let b = try Buf(4608)
    _ = try output.register(b.vmo, size: b.size)
    frames.append(b)
  }
  #expect(has(try s.status(), "state running\n") && engines.list[0].flushes == [.output])
  for i in 0..<4 { _ = output.submit(SubmitSlot(buffer: UInt32(i))) }
  // More pictures: each is the next frame buffer, with the input's tag, its descriptor and its fence.
  for k in 1...2 {
    bits[k].put([UInt8(k)])
    _ = input.submit(SubmitSlot(tag: UInt64(5 + k), buffer: UInt32(k), length: 1))
  }
  var done: [Completion] = []
  poll(h) {
    if let more = try? output.reap(wait: false) { done += more }
    return done.count >= 3
  }
  #expect(done.map { $0.tag } == [5, 6, 7])
  #expect(done.map { $0.fence } == [1, 2, 3])
  #expect(done.allSatisfy { $0.frame == FrameDescriptor.packed(.nv12, width: 64, height: 48) && $0.length == 4608 })
  #expect(done.allSatisfy { $0.flags & VideoFlags.endOfFrame != 0 })
  #expect(done.map { $0.buffer } == [0, 1, 2] && frames[0].get(1) == [5] && frames[2].get(1) == [7])
  #expect(output.timelineValue() == 3)
  var consumed: [Completion] = []
  poll(h) {
    if let more = try? input.reap(wait: false) { consumed += more }
    return consumed.count >= 3
  }
  #expect(consumed.map { $0.tag } == [5, 6, 7])
  // The end of stream: an input with no bytes, and the event.
  _ = input.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 9, buffer: 3, length: 0))
  poll(h) { engines.list[0].inputs.isEmpty && engines.list[0].announced && has((try? s.status()) ?? "", "held 0 submitted 4 completed 4") }
  #expect(try s.event() == "eos")
  let st = try s.status()
  #expect(has(st, "frames 3 bytes-in 3 bytes-out 13824 sequences 1 errors 0\n") && has(st, "copies 0\n"))
  // `flush out` has the engine hand its frames back, drops the pool and tells the engine to let go of it.
  try s.command("flush out\n")
  #expect(engines.list[0].flushes == [.output, .output] && engines.list[0].discards == 1)
  #expect(has(try s.status(), "out rings 8 8 pool 0 held 0 "))
  try s.command("close\n")
  #expect(engines.list[0].closed)
}

@Test func aSequenceAnsweredByReuseFlushesTheEngineAndRequeuesItsFrames() throws {
  let (h, engines) = try modelHarness()
  defer { h.end() }
  var s = try Session(h)
  try s.command("codec h264 dec\n")
  var input = try s.port("in"), output = try s.port("out")
  var bits: [Buf] = []
  var frames: [Buf] = []
  for _ in 0..<2 {
    let b = try Buf(4096)
    _ = try input.register(b.vmo, size: b.size)
    bits.append(b)
  }
  // The pool is there before the sequence, and its buffers are given to the engine.
  for _ in 0..<4 {
    let b = try Buf(4608)
    _ = try output.register(b.vmo, size: b.size)
    frames.append(b)
  }
  try s.command("start\n")
  for i in 0..<4 { _ = output.submit(SubmitSlot(buffer: UInt32(i))) }
  bits[0].put([1])
  _ = input.submit(SubmitSlot(tag: 1, buffer: 0, length: 1))
  poll(h) { has((try? s.status()) ?? "", "state awaiting\n") }
  #expect(try s.event() == "sequence 64 48 nv12 4")
  try s.command("reuse\n")
  #expect(has(try s.status(), "state running\n") && engines.list[0].flushes == [.output])
  // The engine's flush emptied its list; the session gave the four buffers again, and the picture comes.
  var got: [Completion] = []
  poll(h) {
    if let more = try? output.reap(wait: false) { got += more }
    return got.count >= 1
  }
  #expect(got.first?.tag == 1 && got.first?.buffer == 0)
  try s.command("close\n")
}

@Test func anEngineThatFailsStopsTheSessionAndGivesItsBuffersBack() throws {
  let (h, engines) = try modelHarness()
  defer { h.end() }
  var s = try Session(h)
  try s.command("codec h264 dec\n")
  var input = try s.port("in"), output = try s.port("out")
  let b = try Buf(4096), f = try Buf(4608)
  _ = try input.register(b.vmo, size: b.size)
  _ = try output.register(f.vmo, size: f.size)
  try s.command("start\n")
  _ = output.submit(SubmitSlot(buffer: 0))
  _ = input.submit(SubmitSlot(tag: 1, buffer: 0, length: 1))
  poll(h) { has((try? s.status()) ?? "", "held 1 submitted 1") }
  engines.list[0].out.append(.failed(code: VideoError.engine, text: "the firmware reported an error: out of memory"))
  poll(h) { has((try? s.status()) ?? "", "state stopped\n") }
  #expect(try s.event().hasPrefix("error 5 the firmware reported an error"))
  let backIn = try input.reap(wait: true), backOut = try output.reap(wait: true)
  #expect(backIn.first?.flags == VideoFlags.rejected && backOut.first?.flags == VideoFlags.rejected)
  #expect(has(try s.status(), "refused the firmware reported an error: out of memory\n"))
  try s.command("close\n")
}

@Test func aSessionWithNoSlotIsRefusedByAnEngineThatNeedsOne() throws {
  let h = try Harness(
    VideoCatalog.engine(
      images: ["h264dec"], lsids: 1, cores: 4, ready: { true }, makeEngine: { image, ready in ModelEngine(image: image, ready: ready) }))
  defer { h.end() }
  var first = try Session(h)
  var second = try Session(h)
  try second.command("codec h264 dec\n")
  var input = try second.port("in"), output = try second.port("out")
  _ = input
  _ = output
  var refused: NodeError?
  do throws(Client.Failure) { try second.ctl.writeText("start\n") } catch {
    if case .remote(let e) = error { refused = e }
  }
  let secondStatus = try second.status()
  #expect(refused == .unsupported && has(secondStatus, "lsid -\n"))
  try first.command("close\n")
}
