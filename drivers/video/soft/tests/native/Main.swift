// SPDX-License-Identifier: BSD-3-Clause

// bin/video-test: the video class through bin/video-soft, run by the launcher
// (launcher.until=video-test) in boot-video. It opens sessions of the test
// codec through /svc/video-soft/clone and drives them as a player would:
// a decoder's frames with their descriptors and fences, in a pool of VMOs
// the client made; a sequence change's flush, reallocation and requeue; an
// encoder, and what it made decoded again; the refusals of a buffer the host
// holds; sessions that don't see each other; `clone` failing when the memory
// budget is spent and fitting again after a `close`; and the bytes the host
// copied, which are none. It prints each check and exits 0 if all passed.

import IPC
import Node
import Sys

nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: String) {
  print("video-test: \(condition ? "ok" : "FAILED"): \(name)")
  if !condition { failures += 1 }
}

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  if p.isEmpty { return true }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

/// Whether `names` has `name` (Embedded Swift's String has no `==` without the Unicode tables).
func listed(_ names: [String], _ name: String) -> Bool {
  for n in names where VideoText.same(n, name) { return true }
  return false
}

let base = "/svc/video-soft"

/// A VMO and its mapping.
final class Buf: @unchecked Sendable {
  let vmo: Handle
  let map: Mapping
  let size: Int

  init?(_ bytes: Int) {
    size = (bytes + 4095) & ~4095
    guard let v = try? VMO.create(size: size), let m = try? VMO.map(v, length: size) else { return nil }
    vmo = v
    map = m
  }

  func put(_ bytes: [UInt8]) { map.write(bytes, at: 0) }
  func get(_ count: Int) -> [UInt8] { map.read(at: 0, count: count) }
}

func rows(_ row: Int) -> UInt8 { UInt8(truncatingIfNeeded: row &* 5 &+ 3) }

/// A stream of a `w` by `h` picture whose rows each have the value of `rows`, or `flat` if it isn't 0.
func stream(_ w: Int, _ h: Int, flat: UInt8 = 0) -> [UInt8] {
  var out: [UInt8] = [0x56, 0x58, 0x52, 0x31, UInt8(w & 255), UInt8(w >> 8), UInt8(h & 255), UInt8(h >> 8)]
  for row in 0..<h { out += [UInt8(w), flat != 0 ? flat : rows(row)] }
  return out
}

func frame(_ w: Int, _ h: Int, flat: UInt8 = 0) -> [UInt8] {
  var out: [UInt8] = []
  for row in 0..<h { out += [UInt8](repeating: flat != 0 ? flat : rows(row), count: w) }
  return out + [UInt8](repeating: 0x80, count: w * h / 2)
}

func status(_ ns: Namespace, _ path: String) -> String { ns.readText("\(base)/\(path)") ?? "" }

/// A session: its number, its ctl, and what it takes to drive it.
final class Session {
  let ns: Namespace
  let id: Int
  var ctl: NodeIPC.NodeClient

  init?(_ ns: Namespace) {
    self.ns = ns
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
    return try? VideoPortClient(node, slots: 8)
  }

  var status: String { ns.readText("\(base)/\(id)/status") ?? "" }
}

func reapAll(_ port: inout VideoPortClient, count: Int) -> [Completion] {
  var out: [Completion] = []
  while out.count < count {
    guard let more = try? port.reap(wait: true, timeout: 5_000_000_000) else { return out }
    out += more
  }
  return out
}

@main struct VideoTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      print("video-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let caps = status(ns, "caps")
    for l in caps.utf8.split(separator: 0x0A) { print("video-test: caps: \(String(decoding: l, as: UTF8.self))") }
    check(holds(caps, "device soft\n") && holds(caps, "codec vxrle dec formats nv12 "), "caps lists the codec and its formats")
    var names: [String] = []
    for e in (try? ns.list(base)) ?? [] { names.append(e.name) }
    check(listed(names, "caps") && listed(names, "clone") && listed(names, "status"), "the device directory has its files")

    // A decoder: the first sequence, its pool, a frame with its descriptor, fence and pixels.
    guard let dec = Session(ns), dec.command("codec vxrle dec\n"), var din = dec.port("in"), var dout = dec.port("out")
    else {
      check(false, "a decoder session opens with its ports")
      Process.exit(code: 1)
    }
    check((try? dout.attachTimeline()) != nil, "the timeline attaches to the output port")
    var bits: [Buf] = [], frames: [Buf] = []
    for _ in 0..<3 {
      guard let b = Buf(4096), (try? din.register(b.vmo, size: b.size)) != nil else { break }
      bits.append(b)
    }
    check(bits.count == 3, "a pool of three bitstream buffers registers")
    check(dec.command("start\n"), "the decoder starts")
    bits[0].put(stream(64, 48))
    _ = din.submit(SubmitSlot(tag: 77, buffer: 0, length: UInt32(stream(64, 48).count)))
    check(VideoText.same(dec.event(), "sequence 64 48 nv12 2"), "the first sequence is an event asking for two frames")
    for _ in 0..<2 {
      guard let b = Buf(4608), (try? dout.register(b.vmo, size: b.size)) != nil else { break }
      frames.append(b)
    }
    check(holds(dec.status, "state running\n"), "a pool that fits answers the sequence")
    _ = dout.submit(SubmitSlot(buffer: 0))
    let got = reapAll(&dout, count: 1)
    check(got.count == 1 && got[0].tag == 77 && got[0].length == 4608 && got[0].fence == 1, "a frame comes back with its tag, length and fence")
    check(got.first?.frame == FrameDescriptor.packed(.nv12, width: 64, height: 48), "its descriptor says nv12 64 by 48")
    check((try? dout.waitTimeline(1)) != nil && dout.timelineValue() == 1, "the timeline has risen to the fence")
    check(frames[0].get(4608) == frame(64, 48), "the pixels are in the client's own buffer")
    check(reapAll(&din, count: 1).first?.tag == 77, "the bitstream buffer comes back consumed")

    // A sequence change: flush, reallocate, requeue.
    bits[1].put(stream(32, 24))
    _ = din.submit(SubmitSlot(tag: 78, buffer: 1, length: UInt32(stream(32, 24).count)))
    _ = dout.submit(SubmitSlot(buffer: 1))
    check(VideoText.same(dec.event(), "sequence 32 24 nv12 2"), "a new size is a sequence event")
    check(dec.command("flush out\n"), "the client flushes its frame pool")
    let flushed = reapAll(&dout, count: 1)
    check(((flushed.first?.flags ?? 0) & VideoFlags.rejected) != 0 && flushed.first?.length == 0, "the frame buffer the host held comes back unused")
    frames = []
    for _ in 0..<2 {
      guard let b = Buf(4096), (try? dout.register(b.vmo, size: b.size)) != nil else { break }
      frames.append(b)
    }
    _ = dout.submit(SubmitSlot(buffer: 0))
    let second = reapAll(&dout, count: 1)
    check(second.first?.tag == 78 && second.first?.frame == FrameDescriptor.packed(.nv12, width: 32, height: 24), "the held picture decodes into the new pool")
    check(frames[0].get(1152) == frame(32, 24) && second.first?.fence == 2, "its pixels, and the next fence")

    // The host refuses what isn't the client's to give.
    _ = din.submit(SubmitSlot(tag: 1, buffer: 40, length: 4))
    _ = din.submit(SubmitSlot(tag: 2, buffer: 2, offset: 4000, length: 500))
    check(dec.event().utf8.starts(with: "error 1 buffer 40".utf8), "a buffer outside the pool is refused")
    check(dec.event().utf8.starts(with: "error 1 range".utf8), "a range past the buffer is refused")

    // An encoder, and what it made decoded again.
    guard let enc = Session(ns), enc.command("codec vxrle enc\nformat nv12\nsize 16 8\noption max-run 4\n"),
      var ein = enc.port("in"), var eout = enc.port("out"), let fbuf = Buf(4096), let obuf = Buf(4096),
      (try? ein.register(fbuf.vmo, size: fbuf.size)) != nil, (try? eout.register(obuf.vmo, size: obuf.size)) != nil
    else {
      check(false, "an encoder session opens")
      Process.exit(code: 1)
    }
    check(enc.command("start\n"), "the encoder starts")
    fbuf.put(frame(16, 8, flat: 7))
    _ = ein.submit(SubmitSlot(flags: VideoFlags.endOfStream, tag: 5, buffer: 0, length: 192))
    _ = eout.submit(SubmitSlot(buffer: 0))
    let coded = reapAll(&eout, count: 1)
    check(coded.first?.length == 72 && ((coded.first?.flags ?? 0) & VideoFlags.sync) != 0, "the encoder's max-run option shaped its bitstream (72 bytes)")
    check(VideoText.same(enc.event(), "eos"), "the end of stream is an event")

    // What it made, a decoder session of its own reads back as the picture that went in.
    guard let rt = Session(ns), rt.command("codec vxrle dec\n"), var rin = rt.port("in"), var rout = rt.port("out"),
      let rbuf = Buf(4096), let pic = Buf(4096), (try? rin.register(rbuf.vmo, size: rbuf.size)) != nil,
      (try? rout.register(pic.vmo, size: pic.size)) != nil, (try? rout.register(pic.vmo, size: pic.size)) != nil
    else {
      check(false, "a second decoder session opens")
      Process.exit(code: 1)
    }
    check(rt.command("start\n"), "the second decoder starts")
    rbuf.put(obuf.get(Int(coded.first?.length ?? 0)))
    _ = rin.submit(SubmitSlot(tag: 6, buffer: 0, length: coded.first?.length ?? 0))
    check(VideoText.same(rt.event(), "sequence 16 8 nv12 2"), "the encoder's stream is a sequence of its size")
    check(rt.command("reuse\n"), "the pool it has fits")
    _ = rout.submit(SubmitSlot(buffer: 0))
    let back = reapAll(&rout, count: 1)
    check(back.first?.tag == 6 && pic.get(192) == frame(16, 8, flat: 7), "the picture the encoder was given comes back")

    // Sessions are isolated: this one wasn't touched by the others' frames.
    guard let other = Session(ns), other.command("codec vxrle dec\n") else {
      check(false, "another session opens")
      Process.exit(code: 1)
    }
    check(holds(other.status, "state configuring\n") && holds(other.status, "frames 0 "), "a session doesn't see another's frames")

    // The budget: clones until the memory is spent, then one more after a close.
    var open: [Session] = []
    var refused = false
    while !refused, open.count < 32 {
      if let s = Session(ns) { open.append(s) } else { refused = true }
    }
    check(refused && open.count >= 1, "clone fails once the memory budget is spent (\(open.count) more sessions)")
    let full = status(ns, "status")
    check(holds(full, "refused 1\n"), "the device counts the refusal")
    if let last = open.popLast() {
      check(last.command("close\n"), "a session closes")
      check(Session(ns) != nil, "a clone fits again once memory is given back")
    }
    for s in open { _ = s.command("close\n") }
    _ = other.command("close\n")
    check(dec.command("close\n"), "the decoder closes")
    var after: [String] = []
    for e in (try? ns.list(base)) ?? [] { after.append(e.name) }
    check(!listed(after, "0"), "a closed session's directory is gone")

    let end = status(ns, "status")
    for l in end.utf8.split(separator: 0x0A) { print("video-test: status: \(String(decoding: l, as: UTF8.self))") }
    check(holds(end, "budget name=video.copies value=0 unit=bytes limit=0\n"), "the host copied no bytes between a client and a codec")
    print("video-test: \(failures == 0 ? "passed" : "\(failures) failed")")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
