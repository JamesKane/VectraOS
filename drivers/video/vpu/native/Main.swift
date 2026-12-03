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
let frameCount = 6
let bitstreamBytes = 64 * 1024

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
    var units: [[UInt8]] = []
    for f in 0..<frameCount {
      guard let au = PCMStream.accessUnit(width: width, height: height, frame: f), au.count <= bitstreamBytes else {
        check(false, "the stream's access unit \(f) is made")
        finish()
      }
      units.append(au)
    }
    print("vpu-test: the stream is \(frameCount) frames of \(width) by \(height), \(units[0].count) bytes the first, \(units[1].count) the rest")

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
    let poolSize = min(seqBuffers + 2, 12)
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
        let want = PCMStream.nv12(width: width, height: height, frame: Int(c.tag))
        var same = descriptorsOK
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
          // What the bytes are: the first and last row that differ, how many, whether they are another frame's
          // pattern (stale memory), and whether they are right a little later (a picture returned before it was written).
          var bad = 0, firstRow = -1, lastRow = -1
          for y in 0..<height where Array(all[(Int(d.stride0) * y)..<(Int(d.stride0) * y + width)]) != Array(want[(y * width)..<((y + 1) * width)]) {
            bad += 1
            if firstRow < 0 { firstRow = y }
            lastRow = y
          }
          var other = -1
          if firstRow >= 0 {
            for k in 0..<frameCount where k != Int(c.tag) {
              let w2 = PCMStream.nv12(width: width, height: height, frame: k)
              let r = Int(d.stride0) * firstRow
              if Array(all[r..<(r + width)]) == Array(w2[(firstRow * width)..<((firstRow + 1) * width)]) { other = k }
            }
          }
          // The bytes of the first rows that differ: where, what is there and what should be.
          var shown = 0
          for y in 0..<height where shown < 3 {
            let r = Int(d.stride0) * y
            var xs = ""
            var n = 0
            for x in 0..<width where n < 6 && all[r + x] != want[y * width + x] {
              xs += " x\(x):\(all[r + x])/\(want[y * width + x])"
              n += 1
            }
            if n > 0 {
              print("vpu-test:   row \(y) (got/want):\(xs)")
              shown += 1
            }
          }
          sleep(until: Clock.monotonic() + 20_000_000)
          let later = frames[Int(c.buffer)].map.read(at: 0, count: frames[Int(c.buffer)].size)
          var badLater = 0
          for y in 0..<height where Array(later[(Int(d.stride0) * y)..<(Int(d.stride0) * y + width)]) != Array(want[(y * width)..<((y + 1) * width)]) { badLater += 1 }
          // After the CPU's own clean and invalidate of the buffer, then half a second later, then through a new mapping.
          func rowsBad(_ bytes: [UInt8]) -> Int {
            var n = 0
            for y in 0..<height where Array(bytes[(Int(d.stride0) * y)..<(Int(d.stride0) * y + width)]) != Array(want[(y * width)..<((y + 1) * width)]) { n += 1 }
            return n
          }
          try? VMO.cacheCleanInvalidate(frames[Int(c.buffer)].vmo, offset: 0, length: frames[Int(c.buffer)].size)
          let afterInvalidate = rowsBad(frames[Int(c.buffer)].map.read(at: 0, count: frames[Int(c.buffer)].size))
          sleep(until: Clock.monotonic() + 500_000_000)
          let afterHalfSecond = rowsBad(frames[Int(c.buffer)].map.read(at: 0, count: frames[Int(c.buffer)].size))
          var viaNewMapping = -1
          if let again = try? VMO.map(frames[Int(c.buffer)].vmo, length: frames[Int(c.buffer)].size, writable: false) {
            viaNewMapping = rowsBad(again.read(at: 0, count: frames[Int(c.buffer)].size))
          }
          print("vpu-test: bad rows after the client's invalidate \(afterInvalidate), 500 ms later \(afterHalfSecond), through a new mapping \(viaNewMapping)")
          print("vpu-test: frame \(c.tag) in buffer \(c.buffer): \(bad) luma rows differ, \(firstRow) to \(lastRow), the first is frame \(other)'s; 20 ms later \(badLater); flags \(c.flags) strides \(d.stride0) \(d.stride1) offset1 \(d.offset1)")
        }
        if same { exact += 1 }
        got += 1
        _ = dout.submit(SubmitSlot(buffer: c.buffer))
      }
    }
    // The end of stream: the frame that carries it, or the empty buffer the host gives back with the flag.
    while !lastEnd, Clock.monotonic() < deadline {
      guard let done = try? dout.reap(wait: true, timeout: 5_000_000_000) else { break }
      for c in done where c.flags & VideoFlags.endOfStream != 0 { lastEnd = true }
    }
    check(got == frameCount, "\(frameCount) frames come out of the engine (\(got))")
    check(ordered, "the frames come in order, each with the tag of its access unit")
    check(descriptorsOK, "each frame's descriptor says nv12 \(width) by \(height) with its planes' strides \(firstBad)")
    check(exact == got && got > 0, "every frame's pixels equal the stream's samples, byte for byte (\(exact) of \(got)) \(firstBad)")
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
