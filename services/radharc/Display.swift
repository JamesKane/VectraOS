// SPDX-License-Identifier: BSD-3-Clause

// Radharc on the display class (D120): where devmgr has bound a display
// driver (the first `/dev/display<n>` with an output: virtio-gpu's, or
// the Sky1's lit engine's, linlon's), each enabled output gets two
// images of its size that Radharc maps and attaches, and the desk is the
// outputs side by side, left to right in the device's order, tops
// aligned. A frame's damage is copied from the composed desk into the
// image of each output it touches that isn't shown, with what the last
// frames put only in the other (Buffers), and presented there (D146).
// Without a display driver, the boot framebuffer is the one output, as
// before. A thread hears the driver's `outputsChanged`; where an output's
// size changed (a mode set), the images are attached again at the new
// sizes and the desk follows (D147).

import DisplayDevice
import IPC
import Node
import Radharc
import RadharcGPU
import Sys

/// One output's two images, mapped (D146): a frame copies into the one not
/// shown and presents it, so the driver can scan out each as it is and
/// nothing drawn tears.
final class OutputImage {
  let id: UInt32
  let x: Int
  let width: Int
  let height: Int
  let images: [UInt32]
  /// The output's width in millimetres, from its EDID (0: not known), for its default UI scale (D203).
  var millimetres = 0
  let addresses: [UInt]
  let mapping0: Mapping, mapping1: Mapping
  var buffers: Buffers
  /// The GPU's two targets, attached as they are (the frames drawn into them are shown with nothing copied), and the
  /// one shown last; empty where the CPU's copies are what is shown.
  var direct: [UInt32] = []
  init(id: UInt32, x: Int, width: Int, height: Int, images: [UInt32], mapping0: consuming Mapping,
       mapping1: consuming Mapping) {
    self.id = id
    self.x = x
    self.width = width
    self.height = height
    self.images = images
    addresses = unsafe [UInt(bitPattern: mapping0.address), UInt(bitPattern: mapping1.address)]
    self.mapping0 = mapping0
    self.mapping1 = mapping1
    buffers = Buffers(width: UInt32(width), height: UInt32(height))
  }
}

/// The outputs of a display driver, as one desk.
///
/// Its own lock is held over each use of the driver's channel and the outputs: the latch thread shows a direct frame
/// (`presentDirect`) after it drops the state's lock, since the driver's present returns at the display's latch, and
/// a window's present must not wait for that; everything else here is called under the state's lock, which comes first.
final class DisplaySink: @unchecked Sendable {
  let lock = Lock()
  var client: DisplayDeviceIPC.DisplayClient
  var outputs: [OutputImage]
  /// Images of outputs before a resize: detached once the new ones have
  /// been presented, so the driver never shows nothing between.
  var retired: [OutputImage] = []
  var resizes = 0
  var flushes = 0, failures = 0
  /// The driver's outputs since it last said they changed, and how often.
  var changes = 0
  var now = ""

  init(client: consuming DisplayDeviceIPC.DisplayClient, outputs: [OutputImage]) {
    self.client = client
    self.outputs = outputs
  }

  var width: Int { outputs.map { $0.x + $0.width }.max() ?? 0 }
  var height: Int { outputs.map { $0.height }.max() ?? 0 }

  /// What `status` says: each output, `<id> <w>x<h>+<x>`.
  var summary: String { outputs.map { "\($0.id) \($0.width)x\($0.height)+\($0.x)" }.joined(separator: ", ") }

  /// The outputs of the driver at `path`, attached and shown; nil if there
  /// is none, or it has no enabled output.
  static func open(_ ns: Namespace, _ path: String) -> DisplaySink? {
    guard let ch = try? ns.connect(path) else { return nil }
    var client = DisplayDeviceIPC.DisplayClient(channel: ch)
    guard let all = try? client.outputs() else {
      print("radharc: \(path) doesn't answer `outputs`")
      return nil
    }
    // An engine firmware left dark has none: nothing to say.
    guard !all.isEmpty else { return nil }
    let outputs = attach(&client, all)
    guard !outputs.isEmpty else {
      print("radharc: \(path) has no output it can show an image on")
      return nil
    }
    return DisplaySink(client: client, outputs: outputs)
  }

  /// Two images for each enabled output in `all`, attached, the outputs
  /// side by side.
  static func attach(_ client: inout DisplayDeviceIPC.DisplayClient, _ all: [DisplayDeviceIPC.Output]) -> [OutputImage] {
    var outputs: [OutputImage] = []
    var x = 0
    for o in all where o.enabled && o.width > 0 && o.height > 0 {
      let w = Int(o.width), h = Int(o.height), bytes = (w * h * 4 + 4095) & ~4095
      // Two images, the first frame's presented (nothing shown before).
      guard let vmo0 = try? VMO.create(size: bytes), let mapping0 = try? VMO.map(vmo0, length: bytes),
        let dup0 = try? vmo0.duplicate(), let image0 = try? client.attach(vmo: dup0, width: o.width, height: o.height)
      else { continue }
      guard let vmo1 = try? VMO.create(size: bytes), let mapping1 = try? VMO.map(vmo1, length: bytes),
        let dup1 = try? vmo1.duplicate(), let image1 = try? client.attach(vmo: dup1, width: o.width, height: o.height)
      else {
        _ = try? client.detach(image: image0)
        continue
      }
      let output = OutputImage(id: o.id, x: x, width: w, height: h, images: [image0, image1], mapping0: mapping0,
                               mapping1: mapping1)
      output.millimetres = UIScale.edidWidthMillimetres((try? client.edid(output: o.id)) ?? [])
      outputs.append(output)
      x += w
    }
    return outputs
  }

  /// Whether the GPU's frames can be shown as they are: one output, the desk's size.
  func canShowDirect(width: Int, height: Int) -> Bool {
    outputs.count == 1 && outputs[0].x == 0 && outputs[0].width == width && outputs[0].height == height
  }

  /// Attaches the GPU's two targets to the output, so that frames drawn into them are shown with no copy: the driver
  /// pins each target's pages and reads them as they are. False (nothing attached) if it cannot.
  func attachDirect(_ gpu: GPURenderer) -> Bool { lock.withLock { attachDirectLocked(gpu) } }

  func attachDirectLocked(_ gpu: GPURenderer) -> Bool {
    guard gpu.direct, canShowDirect(width: gpu.width, height: gpu.height) else { return false }
    let o = outputs[0]
    var ids: [UInt32] = []
    for i in 0..<2 {
      guard let vmo = gpu.exportTarget(i),
        let id = try? client.attach(vmo: vmo, width: UInt32(o.width), height: UInt32(o.height))
      else {
        for id in ids { _ = try? client.detach(image: id) }
        return false
      }
      ids.append(id)
    }
    o.direct = ids
    return true
  }

  /// Shows target `i` of the GPU as it is: the driver is told of no damage, so it writes nothing back from the CPU's
  /// caches (nothing on the CPU touched the pixels), and the frame is the GPU's, finished, in memory.
  func presentDirect(_ i: Int) -> Bool { lock.withLock { presentDirectLocked(i) } }

  func presentDirectLocked(_ i: Int) -> Bool {
    guard let o = outputs.first, i < o.direct.count else { return false }
    let none = DisplayDeviceIPC.Area(x: 0, y: 0, width: 0, height: 0)
    if (try? client.present(output: o.id, image: o.direct[i], damage: [none])) != nil {
      flushes += 1
      return true
    }
    failures += 1
    return false
  }

  /// The enabled outputs' sizes, as `all` has them.
  static func sizes(_ all: [DisplayDeviceIPC.Output]) -> [Int] {
    all.filter { $0.enabled && $0.width > 0 && $0.height > 0 }.flatMap { [Int($0.id), Int($0.width), Int($0.height)] }
  }

  /// New images for the outputs as `all` has them, where their sizes
  /// changed; the old retired. Whether the outputs are new.
  func reattach(_ all: [DisplayDeviceIPC.Output]) -> Bool { lock.withLock { reattachLocked(all) } }

  func reattachLocked(_ all: [DisplayDeviceIPC.Output]) -> Bool {
    guard Self.sizes(all) != outputs.flatMap({ [Int($0.id), $0.width, $0.height] }) else { return false }
    let fresh = Self.attach(&client, all)
    guard !fresh.isEmpty else { return false }
    retired += outputs
    outputs = fresh
    resizes += 1
    return true
  }

  /// The first display driver at /dev/display<n> with an output it can
  /// show an image on (a board has a driver for each display engine, and
  /// firmware lights one), and its name there.
  static func first(_ ns: Namespace) -> (sink: DisplaySink, name: String)? {
    var n = 0
    while (try? ns.list("/dev/display\(n)")) != nil {
      if let s = open(ns, "/dev/display\(n)/display") { return (s, "display\(n)") }
      n += 1
    }
    return nil
  }

  /// The pixel at (x, y) of the desk in the image its output shows (the last one presented), nil where no output is
  /// there or nothing has been shown on it.
  func shown(x: Int, y: Int) -> UInt32? {
    lock.withLock {
      guard let o = outputs.first(where: { x >= $0.x && x < $0.x + $0.width && y >= 0 && y < $0.height }),
        let front = o.buffers.front
      else { return nil }
      return unsafe UnsafePointer<UInt32>(bitPattern: o.addresses[front] + UInt((y * o.width + x - o.x) * 4))!.pointee
    }
  }

  /// `d` of the composed desk to each output it touches: copied into the
  /// image not shown, with what the last frames put only in the other,
  /// and presented.
  func copy(_ d: Radharc.Rect, from shadow: UnsafeMutablePointer<UInt32>, width: Int) {
    lock.withLock { unsafe copyLocked(d, from: shadow, width: width) }
  }

  func copyLocked(_ d: Radharc.Rect, from shadow: UnsafeMutablePointer<UInt32>, width: Int) {
    for o in outputs {
      let r = d.intersection(Radharc.Rect(x: o.x, y: 0, width: o.width, height: o.height))
      guard !r.isEmpty else { continue }
      let back = o.buffers.back
      let c = o.buffers.draw(DisplayRect(x: UInt32(r.x - o.x), y: UInt32(r.y), width: UInt32(r.width),
                                         height: UInt32(r.height)))
      for y in Int(c.y)..<Int(c.y + c.height) {
        let dst = unsafe UnsafeMutablePointer<UInt32>(bitPattern: o.addresses[back] + UInt(y * o.width * 4))! + Int(c.x)
        unsafe dst.update(from: shadow + y * width + o.x + Int(c.x), count: Int(c.width))
      }
      let area = DisplayDeviceIPC.Area(x: c.x, y: c.y, width: c.width, height: c.height)
      if (try? client.present(output: o.id, image: o.images[back], damage: [area])) != nil {
        o.buffers.shown()
        flushes += 1
      } else {
        failures += 1
      }
    }
    // The images before a resize, once the new are shown.
    for o in retired {
      for i in o.images + o.direct { _ = try? client.detach(image: i) }
    }
    retired = []
  }
}

/// Hears the driver's `outputsChanged` on a channel of its own, for good:
/// each change, the outputs as they are now, for `status`; where their
/// sizes changed, new images attached and the desk resized to them
/// (D147), under the state's lock, which the frames are composed under.
func followOutputs(_ ns: Namespace, _ path: String, _ sink: DisplaySink, _ state: State) {
  guard let ch = try? ns.connect(path) else { return }
  let raw = ch.release()
  _ = try? Thread.spawn {
    var client = DisplayDeviceIPC.DisplayClient(channel: Handle(raw: raw))
    _ = try? client.outputs()
    while let e = try? client.nextEvent() {
      guard case .outputsChanged = e else { continue }
      let all = (try? client.outputs()) ?? []
      let now = all.filter { $0.enabled }.map { "\($0.id) \($0.width)x\($0.height)" }
      let resized = state.lock.withLock { () -> Bool in
        sink.changes += 1
        sink.now = now.joined(separator: ", ")
        guard sink.reattach(all) else { return false }
        state.resizeDesk(width: sink.width, height: sink.height)
        return true
      }
      print("radharc: the outputs changed: \(now.isEmpty ? "none" : now.joined(separator: ", "))"
        + (resized ? "; the desk is \(sink.width)x\(sink.height)" : ""))
    }
  }.release()
}
