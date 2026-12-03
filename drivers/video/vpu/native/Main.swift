// SPDX-License-Identifier: BSD-3-Clause

// bin/vpu-test (vpu-test(8)): the Sky1's video engine decoding H.264 through the video class, run by the launcher
// (`start vpu-test`, as board-test does). It makes the stream itself (VideoH264: Baseline, every macroblock I_PCM,
// each frame a pattern of its number, so the right output is the input's own samples), opens a decoder session of
// the first video device that is the engine's, gives it a pool of bitstream buffers and, once the engine's
// `sequence` event says what it needs, a pool of frame buffers, all write-combining VMOs of its own, submits the
// access units and the end of stream, and compares each frame that comes back, byte for byte, with the pixels it
// wrote. Where no device is the engine's it fails (board-test starts it only where the engine is bound).

import IPC
import Node
import Sys

nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: String) {
  print("vpu-test: \(condition ? "ok" : "FAILED"): \(name)")
  if !condition { failures += 1 }
}

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  if p.isEmpty { return true }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

func finish() -> Never {
  print("vpu-test: \(failures == 0 ? "passed" : "\(failures) failed")")
  Process.exit(code: failures == 0 ? 0 : 1)
}

/// The picture: 160 by 144 is the smallest size the engine's decoder takes that is whole macroblocks (04 section 4.2.6: 144).
let width = 160
let height = 144
/// The stream's pictures (PCMStream.codedFrames): I an IDR picture, S a P picture all skipped, M a P picture
/// mixing skipped and I_PCM macroblocks. Its first five are I P P I P.
let pattern = "ISMIMSMMISMS"
let frameCount = pattern.utf8.count
/// The frames the client keeps before it returns them, so a buffer the engine still uses as a reference is not
/// written by a premature queueing: the output would show it in the pictures that copy from it.
let heldMax = 3
let bitstreamBytes = 64 * 1024

/// Whether the visible rows of the frame in `buf`, through the descriptor's strides, are `want` (nv12, no padding).
func visibleMatches(_ buf: Buf, _ d: FrameDescriptor, _ want: [UInt8]) -> Bool {
  let all = buf.map.read(at: 0, count: buf.size)
  for y in 0..<height {
    let row = Int(d.stride0) * y
    if Array(all[row..<(row + width)]) != Array(want[(y * width)..<((y + 1) * width)]) { return false }
  }
  for y in 0..<(height / 2) {
    let row = Int(d.offset1) + Int(d.stride1) * y
    if Array(all[row..<(row + width)]) != Array(want[(width * height + y * width)..<(width * height + (y + 1) * width)]) { return false }
  }
  return true
}

/// A frame the client holds: its buffer, its picture's number and its descriptor.
struct HeldFrame {
  var buffer: UInt32
  var picture: Int
  var descriptor: FrameDescriptor
}

/// A write-combining VMO and its mapping, as the engine, which isn't coherent, needs it (D207).
final class Buf: @unchecked Sendable {
  let vmo: Handle
  let map: Mapping
  let size: Int

  init?(_ bytes: Int) {
    size = (bytes + 4095) & ~4095
    guard let v = try? VMO.create(size: size), (try? VMO.setCachePolicy(v, .writeCombining)) != nil,
      let m = try? VMO.map(v, length: size)
    else { return nil }
    vmo = v
    map = m
  }
}

/// A session of the engine's host.
final class Session {
  let ns: Namespace
  let base: String
  let id: Int
  var ctl: NodeIPC.NodeClient

  init?(_ ns: Namespace, base: String) {
    self.ns = ns
    self.base = base
    guard var clone = try? ns.open("\(base)/clone"), let bytes = try? clone.read("", offset: 0, max: 16), bytes.count > 1
    else { return nil }
    var n = 0
    for c in bytes where c >= 0x30 && c <= 0x39 { n = n * 10 + Int(c - 0x30) }
    id = n
    guard let c = try? ns.open("\(base)/\(n)/ctl") else { return nil }
    ctl = c
  }

  func command(_ text: String) -> Bool { (try? ctl.write("", offset: 0, Array(text.utf8))) != nil }

  func event() -> String {
    guard let bytes = try? ctl.read("", offset: 0, max: 256) else { return "" }
    return String(decoding: bytes.dropLast(), as: UTF8.self)
  }

  func port(_ role: String) -> VideoPortClient? {
    guard let node = try? ns.open("\(base)/\(id)/\(role)") else { return nil }
    return try? VideoPortClient(node, slots: 16)
  }

  var status: String { ns.readText("\(base)/\(id)/status") ?? "" }

  /// Waits (bounded) for the session's status to say `part`.
  func waitStatus(_ part: String, seconds: Int64) -> Bool {
    let deadline = Clock.monotonic() + seconds * 1_000_000_000
    while Clock.monotonic() < deadline {
      if holds(status, part) { return true }
      sleep(until: Clock.monotonic() + 5_000_000)
    }
    return holds(status, part)
  }
}

func print(lines text: String, prefix: String) {
  for l in text.utf8.split(separator: 0x0A) { print("vpu-test: \(prefix): \(String(decoding: l, as: UTF8.self))") }
}

/// The base path of the first video device that is the engine's, or nil.
func findEngine(_ ns: Namespace) -> String? {
  guard let entries = try? ns.list("/dev/video") else { return nil }
  for e in entries {
    let path = "/dev/video/\(e.name)"
    if let caps = ns.readText("\(path)/caps"), holds(caps, "device vpu\n") { return path }
  }
  return nil
}

@main struct VPUTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      print("vpu-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    guard let base = findEngine(ns) else {
      // board-test starts this only where the engine is bound: no device is a failure, not a skip.
      var seen = ""
      for e in (try? ns.list("/dev")) ?? [] { seen += " " + e.name }
      print("vpu-test: FAILED: no video device is the engine's (/dev holds:\(seen))")
      Process.exit(code: 1)
    }
    print("vpu-test: the engine is \(base)")
    print(lines: ns.readText("\(base)/caps") ?? "", prefix: "caps")

    // The stream: the access units, and what each decodes to.
    guard let coded = PCMStream.codedFrames(pattern, width: width, height: height) else {
      check(false, "the stream's pictures are made")
      finish()
    }
    let wanted = PCMStream.expected(width: width, height: height, frames: coded)
    var units: [[UInt8]] = []
    for f in 0..<frameCount {
      guard let au = PCMStream.accessUnit(width: width, height: height, coded: coded[f], first: f == 0), au.count <= bitstreamBytes
      else {
        check(false, "the stream's access unit \(f) is made")
        finish()
      }
      units.append(au)
    }
    print("vpu-test: the stream \(pattern) is \(frameCount) frames of \(width) by \(height), \(units[0].count) bytes the first")
    var sizes = ""
    for f in 1..<frameCount { sizes += " \(units[f].count)" }
    print("vpu-test: the other access units are\(sizes) bytes")

    guard let dec = Session(ns, base: base), dec.command("codec h264 dec\nformat nv12\n"), var din = dec.port("in"),
      var dout = dec.port("out")
    else {
      check(false, "a decoder session opens with its ports")
      finish()
    }
    check((try? dout.attachTimeline()) != nil, "the timeline attaches to the output port")
    var bits: [Buf] = []
    for _ in 0...frameCount {
      guard let b = Buf(bitstreamBytes), (try? din.register(b.vmo, size: b.size)) != nil else { break }
      bits.append(b)
    }
    check(bits.count == frameCount + 1, "a pool of \(frameCount + 1) bitstream buffers registers")
    let started = dec.command("start\n")
    check(started, "the decoder starts on the engine")
    if !started {
      print(lines: dec.status, prefix: "status")
      finish()
    }

    // The first access unit: the engine finds the sequence and asks for frames.
    bits[0].map.write(units[0], at: 0)
    _ = din.submit(SubmitSlot(flags: 0, tag: 0, buffer: 0, length: UInt32(units[0].count)))
    let sequenced = dec.waitStatus("state awaiting\n", seconds: 5)
    check(sequenced, "the engine reports a sequence from the first access unit")
    if !sequenced {
      print(lines: dec.status, prefix: "status")
      finish()
    }
    let sequence = dec.event()
    print("vpu-test: event: \(sequence)")
    var words: [String] = []
    for w in sequence.utf8.split(separator: 0x20) { words.append(String(decoding: w, as: UTF8.self)) }
    var seqW = 0, seqH = 0, seqBuffers = 0
    if words.count == 5, VideoText.same(words[0], "sequence"), VideoText.same(words[3], "nv12") {
      seqW = VideoText.number(words[1]) ?? 0
      seqH = VideoText.number(words[2]) ?? 0
      seqBuffers = VideoText.number(words[4]) ?? 0
    }
    check(seqW >= width && seqH >= height && seqBuffers >= 4, "the sequence is at least \(width) by \(height) in nv12 asking for 4 frames or more")

    // The frame pool: more than it asks for, so frames can be held while others are decoded.
    var frames: [Buf] = []
    let poolSize = min(seqBuffers + heldMax + 1, 16)
    for _ in 0..<poolSize {
      guard let b = Buf(seqW * seqH * 3 / 2), (try? dout.register(b.vmo, size: b.size)) != nil else { break }
      frames.append(b)
    }
    check(frames.count == poolSize && poolSize >= 4, "a pool of \(poolSize) frame buffers registers")
    check(dec.waitStatus("state running\n", seconds: 5), "a pool that fits answers the sequence")
    for i in 0..<frames.count { _ = dout.submit(SubmitSlot(buffer: UInt32(i))) }

    // The rest of the stream, then its end.
    for f in 1..<frameCount {
      bits[f].map.write(units[f], at: 0)
      _ = din.submit(SubmitSlot(flags: 0, tag: UInt64(f), buffer: UInt32(f), length: UInt32(units[f].count)))
    }
    _ = din.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 99, buffer: UInt32(frameCount), length: 0))

    // The frames, in order, with their tags, and their pixels against what the stream said.
    var got = 0
    var exact = 0
    var ordered = true
    var lastEnd = false
    var timelineOK = true
    var descriptorsOK = true
    var firstBad = ""
    var held: [HeldFrame] = []
    var heldTotal = 0
    var heldIntact = 0
    var referenceFlags = 0
    var decodeOnlyFlags = 0
    var flagLines = ""
    let deadline = Clock.monotonic() + 20_000_000_000
    while got < frameCount, Clock.monotonic() < deadline {
      guard let done = try? dout.reap(wait: true, timeout: 5_000_000_000) else { break }
      for c in done {
        if c.length == 0 || c.frame == nil {
          print("vpu-test: a frame buffer came back with no picture: flags \(c.flags) status \(c.status) buffer \(c.buffer)")
          if c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
          _ = dout.submit(SubmitSlot(buffer: c.buffer))
          continue
        }
        if Int(c.tag) != got { ordered = false }
        if c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
        guard let d = c.frame, Int(c.buffer) < frames.count else { continue }
        if d.format != .nv12 || Int(d.width) != width || Int(d.height) != height || Int(d.stride0) < width || Int(d.stride1) < width
          || Int(d.offset1) < Int(d.stride0) * height
        {
          descriptorsOK = false
          if firstBad.isEmpty { firstBad = "frame \(got): format \(d.format.rawValue) \(d.width)x\(d.height) strides \(d.stride0) \(d.stride1) offset1 \(d.offset1)" }
        }
        if c.fence == 0 || (try? dout.waitTimeline(c.fence, timeout: 1_000_000_000)) == nil { timelineOK = false }
        // Compare the visible area, row by row, through the descriptor.
        let all = frames[Int(c.buffer)].map.read(at: 0, count: frames[Int(c.buffer)].size)
        guard Int(c.tag) < frameCount else {
          ordered = false
          continue
        }
        let want = wanted[Int(c.tag)]
        var same = descriptorsOK
        if c.flags & VideoFlags.reference != 0 { referenceFlags += 1 }
        if c.flags & VideoFlags.decodeOnly != 0 { decodeOnlyFlags += 1 }
        flagLines += " \(c.tag):\(c.flags)"
        if same {
          for y in 0..<height {
            let row = Int(d.stride0) * y
            if Array(all[row..<(row + width)]) != Array(want[(y * width)..<((y + 1) * width)]) {
              same = false
              if firstBad.isEmpty { firstBad = "frame \(c.tag): luma row \(y) differs" }
              break
            }
          }
          for y in 0..<(height / 2) where same {
            let row = Int(d.offset1) + Int(d.stride1) * y
            if Array(all[row..<(row + width)]) != Array(want[(width * height + y * width)..<(width * height + (y + 1) * width)]) {
              same = false
              if firstBad.isEmpty { firstBad = "frame \(c.tag): chroma row \(y) differs" }
            }
          }
        }
        if !same && descriptorsOK {
          // Which luma rows differ.
          var rowsBad = ""
          var n = 0
          for y in 0..<height where n < 16 && Array(all[(Int(d.stride0) * y)..<(Int(d.stride0) * y + width)]) != Array(want[(y * width)..<((y + 1) * width)]) {
            rowsBad += " \(y)"
            n += 1
          }
          print("vpu-test: frame \(c.tag) in buffer \(c.buffer): luma rows that differ:\(rowsBad)")
        }
        if same { exact += 1 }
        got += 1
        // The client keeps the frame for a while and checks it again when it returns it: the engine must not have
        // written it meanwhile, whatever its flags say.
        held.append(HeldFrame(buffer: c.buffer, picture: Int(c.tag), descriptor: d))
        while held.count > heldMax {
          let h = held.removeFirst()
          heldTotal += 1
          if descriptorsOK, visibleMatches(frames[Int(h.buffer)], h.descriptor, wanted[h.picture]) { heldIntact += 1 }
          _ = dout.submit(SubmitSlot(buffer: h.buffer))
        }
      }
    }
    // The held frames go back, after the same check, and one of them takes the end of stream.
    for h in held {
      heldTotal += 1
      if descriptorsOK, visibleMatches(frames[Int(h.buffer)], h.descriptor, wanted[h.picture]) { heldIntact += 1 }
      _ = dout.submit(SubmitSlot(buffer: h.buffer))
    }
    held = []
    // The end of stream: the frame that carries it, or the empty buffer the host gives back with the flag.
    while !lastEnd, Clock.monotonic() < deadline {
      guard let done = try? dout.reap(wait: true, timeout: 5_000_000_000) else { break }
      for c in done where c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
    }
    check(got == frameCount, "\(frameCount) frames come out of the engine (\(got))")
    check(ordered, "the frames come in order, each with the tag of its access unit")
    check(descriptorsOK, "each frame's descriptor says nv12 \(width) by \(height) with its planes' strides \(firstBad)")
    check(exact == got && got > 0, "every frame's pixels equal the stream's samples, byte for byte (\(exact) of \(got)) \(firstBad)")
    check(heldTotal == got && heldIntact == heldTotal, "each frame held for \(heldMax) others was unchanged when it was returned (\(heldIntact) of \(heldTotal))")
    print("vpu-test: picture:flags\(flagLines); \(referenceFlags) frames flagged reference, \(decodeOnlyFlags) decode-only")
    check(timelineOK, "each frame's fence was reached on the timeline")
    check(lastEnd, "the end of stream comes back on the output port")
    // The input side: each access unit and the end of stream come back consumed.
    var consumed = 0
    while consumed < frameCount + 1, let done = try? din.reap(wait: true, timeout: 5_000_000_000) { consumed += done.count }
    check(consumed == frameCount + 1, "every bitstream buffer comes back consumed (\(consumed))")
    if consumed == frameCount + 1 {
      // The event is there once the end of stream's input has come back; a read of ctl would wait for it forever.
      let end = dec.event()
      check(VideoText.same(end, "eos"), "the end of stream is an event (\(end))")
    }
    check(holds(dec.status, "copies 0\n"), "the host copied no bytes")
    print(lines: dec.status, prefix: "status")
    check(dec.command("close\n"), "the session closes")
    print(lines: ns.readText("\(base)/status") ?? "", prefix: "device")
    finish()
  }
}
