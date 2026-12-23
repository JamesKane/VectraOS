// SPDX-License-Identifier: BSD-3-Clause

// Radharc on the display class (D120): where devmgr has bound a display
// driver (the first `/dev/display<n>` with an output: virtio-gpu's, or
// the Sky1's lit engine's, linlon's), each enabled output gets two
// images of its size that the driver makes and Radharc maps, and the desk is the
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
import Sys

/// An image the driver made, mapped: its number, its pixels from one row to the next, its pages and where they are.
struct MadeImage: ~Copyable {
  let id: UInt32
  let stride: Int
  var memory: Handle?
  var mapping: Mapping?
  let address: UInt

  /// Nil, with nothing left in the driver, where it makes none or its pages can't be mapped.
  init?(_ client: inout DisplayDeviceIPC.DisplayClient, width: Int, height: Int) {
    guard let made = try? client.makeImage(width: UInt32(width), height: UInt32(height)) else { return nil }
    let id = made.id, row = Int(made.rowBytes)
    let memory = made.takeMemory()
    guard row >= width * 4, row & 3 == 0, let mapping = try? Mapping(shared: memory, length: UInt64(row * height)) else {
      _ = try? client.detach(image: id)
      return nil
    }
    self.id = id
    stride = row / 4
    address = unsafe UInt(bitPattern: mapping.address)
    self.memory = .some(memory)
    self.mapping = .some(mapping)
  }
}

/// One output's two images, mapped (D146): a frame copies into the one not
/// shown and presents it, so the driver can scan out each as it is and
/// nothing drawn tears.
final class OutputImage {
  let id: UInt32
  let x: Int
  let width: Int
  let height: Int
  /// The pixels from one row of an image to the next: every image of one size has the same.
  let stride: Int
  /// The driver's id for each image, and the VMO behind it (kept so that a frame can be handed over: D210).
  var images: [UInt32]
  var vmo0: Handle?, vmo1: Handle?
  /// Frames presented on this output, counting from 1 (the serial `Capture` gives).
  var presented: UInt64 = 0
  /// Whether the image last drawn into each slot had a trusted surface in it (D111): a frame is never served of one.
  var secure = [false, false]
  /// What is on the glass after a frame was handed over, until the next present replaces it: the image's mapping (for
  /// `pixel`) and the driver's id for it, detached then.
  var glass: Mapping?
  var glassAddress: UInt = 0
  /// The GPU's target last shown, where frames are shown as they are, and whether the one drawn into each had a
  /// trusted surface in it; and whether the shown one was handed over.
  var directShown: Int?
  var directSecure = [false, false]
  var directHeld = false
  var glassVmo: Handle?
  var glassImages: [UInt32] = []
  /// The output's width in millimetres, from its EDID (0: not known), for its default UI scale (D203).
  var millimetres = 0
  /// Its mode's refresh in millihertz (0: the driver doesn't say).
  var refresh: UInt32 = 0
  var addresses: [UInt]
  var mapping0: Mapping?, mapping1: Mapping?
  var buffers: Buffers
  /// The GPU's two targets, attached as they are (the frames drawn into them are shown with nothing copied), and the
  /// one shown last; empty where the CPU's copies are what is shown.
  var direct: [UInt32] = []
  init(id: UInt32, x: Int, width: Int, height: Int, _ first: consuming MadeImage, _ second: consuming MadeImage) {
    self.id = id
    self.x = x
    self.width = width
    self.height = height
    stride = first.stride
    images = [first.id, second.id]
    addresses = [first.address, second.address]
    vmo0 = first.memory.take()
    vmo1 = second.memory.take()
    mapping0 = first.mapping.take()
    mapping1 = second.mapping.take()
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
  /// The outputs' images are gone, or some are, and new ones are to be made whatever the sizes.
  var remake = false
  var flushes = 0, failures = 0
  /// When the first output's last present latched, until taken (D214).
  var latchedAt: Int64 = 0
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
      let w = Int(o.width), h = Int(o.height)
      // Two images, the first frame's presented (nothing shown before).
      guard let first = MadeImage(&client, width: w, height: h) else {
        print("radharc: output \(o.id), \(w)x\(h): the display driver makes no image for it")
        continue
      }
      let made = first.id, stride = first.stride
      guard let second = MadeImage(&client, width: w, height: h), second.stride == stride else {
        print("radharc: output \(o.id), \(w)x\(h): the display driver makes no second image for it")
        _ = try? client.detach(image: made)
        continue
      }
      let output = OutputImage(id: o.id, x: x, width: w, height: h, first, second)
      output.millimetres = UIScale.edidWidthMillimetres((try? client.edid(output: o.id)) ?? [])
      output.refresh = o.refresh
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

  /// Target `i` of the GPU was drawn with (or without) a trusted surface in it.
  func directDrawn(_ i: Int, secure: Bool) {
    lock.withLock {
      guard let o = outputs.first, i >= 0, i < o.directSecure.count else { return }
      o.directSecure[i] = secure
    }
  }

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
    o.glassImages += o.direct
    o.direct = ids
    o.directShown = nil
    return true
  }

  /// The GPU's targets are no more (its context was lost): the next frames are the CPU's, or new targets'. The old
  /// ones leave the driver once the next present has replaced them on the glass.
  func dropDirect() {
    lock.withLock {
      for o in outputs {
        o.glassImages += o.direct
        o.direct = []
        o.directShown = nil
        o.directHeld = false
      }
    }
  }

  /// Shows target `i` of the GPU as it is: the driver is told of no damage, so it writes nothing back from the CPU's
  /// caches (nothing on the CPU touched the pixels), and the frame is the GPU's, finished, in memory.
  func presentDirect(_ i: Int) -> Bool { lock.withLock { presentDirectLocked(i) } }

  func presentDirectLocked(_ i: Int) -> Bool {
    guard let o = outputs.first, i < o.direct.count else { return false }
    let none = DisplayDeviceIPC.Area(x: 0, y: 0, width: 0, height: 0)
    if (try? client.present(output: o.id, image: o.direct[i], damage: [none])) != nil {
      noteLatch(o.id)
      o.directShown = i
      o.presented += 1
      // What a frame handed over left on the glass is replaced now.
      for id in o.glassImages { _ = try? client.detach(image: id) }
      o.glassImages = []
      o.directHeld = false
      flushes += 1
      return true
    }
    failures += 1
    return false
  }

  /// Output `output` set to `mode`; no frame is presented meanwhile.
  func setMode(_ output: UInt32, _ mode: DisplayDeviceIPC.Mode) -> Bool {
    lock.withLock { (try? client.setMode(output: output, mode: mode)) != nil }
  }

  /// The enabled outputs' sizes, as `all` has them.
  static func sizes(_ all: [DisplayDeviceIPC.Output]) -> [Int] {
    all.filter { $0.enabled && $0.width > 0 && $0.height > 0 }.flatMap { [Int($0.id), Int($0.width), Int($0.height)] }
  }

  /// The driver has started again, and `raw` is a connection to it, which this keeps: the images were the old one's, and new ones are made. Whether the
  /// outputs are new; where it has none yet, they are made once it says it has (`reattach`).
  func reopened(channel raw: UInt64, _ all: [DisplayDeviceIPC.Output]) -> Bool {
    lock.withLock {
      client = DisplayDeviceIPC.DisplayClient(channel: Handle(raw: raw))
      // Nothing of the old connection is left to detach.
      for o in outputs + retired {
        o.images = [0, 0]
        o.direct = []
        o.directShown = nil
        o.directHeld = false
        o.glassImages = []
      }
      remake = true
      return reattachLocked(all)
    }
  }

  /// New images for the outputs as `all` has them, where their sizes
  /// changed; the old retired. Whether the outputs are new.
  func reattach(_ all: [DisplayDeviceIPC.Output]) -> Bool { lock.withLock { reattachLocked(all) } }

  func reattachLocked(_ all: [DisplayDeviceIPC.Output]) -> Bool {
    // A mode of the same size may have another refresh.
    for o in outputs { o.refresh = all.first { $0.id == o.id }?.refresh ?? o.refresh }
    let sizes = Self.sizes(all)
    guard !sizes.isEmpty, remake || sizes != outputs.flatMap({ [Int($0.id), $0.width, $0.height] }) else { return false }
    // The driver keeps so many images for a connection (display-device-display(5)): those on no screen go first.
    for o in outputs where !remake { _ = try? client.detach(image: o.images[o.buffers.back]) }
    let fresh = Self.attach(&client, all)
    remake = fresh.isEmpty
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
      // A frame handed over stays on the glass in its own pages until the next present.
      guard let o = outputs.first(where: { x >= $0.x && x < $0.x + $0.width && y >= 0 && y < $0.height }) else { return nil }
      if o.glassAddress != 0 {
        return unsafe UnsafePointer<UInt32>(bitPattern: o.glassAddress + UInt((y * o.stride + x - o.x) * 4))!.pointee
      }
      guard let front = o.buffers.front else { return nil }
      return unsafe UnsafePointer<UInt32>(bitPattern: o.addresses[front] + UInt((y * o.stride + x - o.x) * 4))!.pointee
    }
  }

  /// What `takeFrame` gives, or why not.
  /// The handle is a raw one, for the caller to own.
  enum Taken {
    case frame(image: UInt64, width: Int, height: Int, stride: Int, serial: UInt64)
    case refused(RadharcIPC.CaptureError)
  }

  /// The image output `id` last presented, handed over (D210): a read-only handle to its pages. The output shows it
  /// until its next present; a new image takes its place in the rotation (nothing is copied), and the driver's id for
  /// the old is detached once the next present has replaced it on the glass. `secure`: a trusted surface is up now.
  func takeFrame(output id: UInt32, secure: Bool, gpu: GPURenderer?) -> Taken {
    lock.withLock { takeFrameLocked(output: id, secure: secure, gpu: gpu) }
  }

  func takeFrameLocked(output id: UInt32, secure: Bool, gpu: GPURenderer?) -> Taken {
    guard let o = outputs.first(where: { $0.id == id }) else { return .refused(.invalid) }
    // Frames shown as they are by the GPU are its targets: handed over from there.
    if !o.direct.isEmpty {
      guard let gpu else { return .refused(.invalid) }
      return takeDirectLocked(o, secure: secure, gpu)
    }
    guard let front = o.buffers.front, o.presented > 0 else { return .refused(.nothing) }
    // A frame is never made of a trusted surface, nor of an image that holds one.
    guard !secure, !o.secure[front] else { return .refused(.secure) }
    // Asked again before the next present: the same image, still on the glass.
    if o.glassAddress != 0 {
      guard let again = try? o.glassVmo?.duplicate(captureRights) else { return .refused(.invalid) }
      return .frame(image: again.release(), width: o.width, height: o.height, stride: o.stride, serial: o.presented)
    }
    // The replacement first: nothing changes if it can't be made.
    guard var fresh = MadeImage(&client, width: o.width, height: o.height) else { return .refused(.invalid) }
    let image = fresh.id
    guard fresh.stride == o.stride else {
      _ = try? client.detach(image: image)
      return .refused(.invalid)
    }
    let given: Handle?
    if front == 0 { given = try? o.vmo0?.duplicate(captureRights) }
    else { given = try? o.vmo1?.duplicate(captureRights) }
    guard let given else {
      _ = try? client.detach(image: image)
      return .refused(.invalid)
    }
    o.glassImages.append(o.images[front])
    o.glassAddress = o.addresses[front]
    o.images[front] = image
    o.addresses[front] = fresh.address
    // The old pages stay mapped until they leave the glass; the new image lacks everything.
    if front == 0 {
      o.glass = o.mapping0.take()
      o.mapping0 = fresh.mapping.take()
      o.glassVmo = o.vmo0.take()
      o.vmo0 = fresh.memory.take()
    } else {
      o.glass = o.mapping1.take()
      o.mapping1 = fresh.mapping.take()
      o.glassVmo = o.vmo1.take()
      o.vmo1 = fresh.memory.take()
    }
    o.buffers.replaced(front)
    o.secure[front] = false
    return .frame(image: given.release(), width: o.width, height: o.height, stride: o.stride, serial: o.presented)
  }

  /// The GPU's target the output last showed, handed over as `takeFrameLocked` hands over an image: a new target takes
  /// its place in the rotation, attached to the display, and the old one's id is detached once the next frame has
  /// replaced it on the glass.
  func takeDirectLocked(_ o: OutputImage, secure: Bool, _ gpu: GPURenderer) -> Taken {
    guard let shown = o.directShown, o.presented > 0 else { return .refused(.nothing) }
    guard !secure, !o.directSecure[shown] else { return .refused(.secure) }
    if o.directHeld {
      guard let again = gpu.exportHeld() else { return .refused(.invalid) }
      return .frame(image: again.release(), width: o.width, height: o.height, stride: o.stride, serial: o.presented)
    }
    var fresh: UInt32?
    let w = UInt32(o.width), h = UInt32(o.height)
    let given = gpu.replaceTarget(shown) { (vmo: consuming Handle) -> Bool in
      fresh = try? client.attach(vmo: vmo, width: w, height: h)
      return fresh != nil
    }
    guard let given, let fresh else { return .refused(.invalid) }
    o.glassImages.append(o.direct[shown])
    o.direct[shown] = fresh
    o.directHeld = true
    o.directSecure[shown] = false
    return .frame(image: given.release(), width: o.width, height: o.height, stride: o.stride, serial: o.presented)
  }

  /// `d` of the composed desk to each output it touches: copied into the
  /// image not shown, with what the last frames put only in the other,
  /// and presented.
  func copy(_ d: Radharc.Rect, from shadow: UnsafeMutablePointer<UInt32>, width: Int, secure: Bool) {
    lock.withLock { unsafe copyLocked(d, from: shadow, width: width, secure: secure) }
  }

  /// Asks when the present just made latched; the lock is held.
  func noteLatch(_ output: UInt32) { latchedAt = (try? client.latched(output: output)) ?? 0 }

  /// The latest such time, once (0: none since the last asked).
  func takeLatched() -> Int64 {
    lock.withLock {
      defer { latchedAt = 0 }
      return latchedAt
    }
  }

  /// The first output's refresh, in millihertz.
  var refresh: UInt32 { lock.withLock { outputs.first?.refresh ?? 0 } }

  func copyLocked(_ d: Radharc.Rect, from shadow: UnsafeMutablePointer<UInt32>, width: Int, secure: Bool) {
    for o in outputs {
      let r = d.intersection(Radharc.Rect(x: o.x, y: 0, width: o.width, height: o.height))
      guard !r.isEmpty else { continue }
      let back = o.buffers.back
      let c = o.buffers.draw(DisplayRect(x: UInt32(r.x - o.x), y: UInt32(r.y), width: UInt32(r.width),
                                         height: UInt32(r.height)))
      for y in Int(c.y)..<Int(c.y + c.height) {
        let dst = unsafe UnsafeMutablePointer<UInt32>(bitPattern: o.addresses[back] + UInt(y * o.stride * 4))! + Int(c.x)
        unsafe dst.update(from: shadow + y * width + o.x + Int(c.x), count: Int(c.width))
      }
      let area = DisplayDeviceIPC.Area(x: c.x, y: c.y, width: c.width, height: c.height)
      if (try? client.present(output: o.id, image: o.images[back], damage: [area])) != nil {
        if o === outputs.first { noteLatch(o.id) }
        o.buffers.shown()
        o.presented += 1
        o.secure[back] = secure
        // What a frame handed over left on the glass is replaced now.
        for id in o.glassImages { _ = try? client.detach(image: id) }
        o.glassImages = []
        o.glass = nil
        o.glassAddress = 0
        o.glassVmo = nil
        flushes += 1
      } else {
        failures += 1
      }
    }
    // The images before a resize, once the new are shown.
    for o in retired {
      for i in o.images + o.direct + o.glassImages { _ = try? client.detach(image: i) }
    }
    retired = []
  }
}

/// Each enabled output set to its monitor's preferred mode where it
/// should be (`wantsPreferredMode`); the driver then says the outputs
/// changed. `monitors` is the EDID last seen on each. Called with no lock
/// held: a mode takes the driver a while. The mode is set on the sink's
/// channel, which presents and so owns the output (display-device-display(5)).
func preferModes(_ client: inout DisplayDeviceIPC.DisplayClient, _ sink: DisplaySink, _ all: [DisplayDeviceIPC.Output],
                 _ monitors: inout [(output: UInt32, edid: [UInt8])]) {
  for o in all where o.enabled {
    let modes = (try? client.modes(output: o.id)) ?? []
    guard let preferred = modes.first else { continue }
    let edid = (try? client.edid(output: o.id)) ?? []
    let seen = monitors.firstIndex { $0.output == o.id }
    let new = seen.map { monitors[$0].edid != edid } ?? true
    if let seen { monitors[seen].edid = edid } else { monitors.append((o.id, edid)) }
    guard wantsPreferredMode(width: o.width, height: o.height, modes: modes.map { ($0.width, $0.height) }, newMonitor: new)
    else { continue }
    let set = sink.setMode(o.id, preferred)
    print("radharc: output \(o.id) was \(o.width)x\(o.height); its monitor's \(preferred.width)x\(preferred.height) "
      + (set ? "set" : "could not be set"))
  }
}

/// Hears the driver's `outputsChanged` on a channel of its own, for good:
/// each change, the outputs as they are now, for `status`; where their
/// sizes changed, new images attached and the desk resized to them
/// (D147), under the state's lock, which the frames are composed under.
func followOutputs(_ ns: Namespace, _ path: String, _ sink: DisplaySink, _ state: State) {
  guard let ch = try? ns.connect(path) else { return }
  let first = ch.release()
  _ = try? Thread.spawn {
    var raw = first
    var backoff = Backoff()
    var monitors: [(output: UInt32, edid: [UInt8])] = []
    // The outputs as they are first, for a change made before this channel
    // heard of any; then at each change.
    var told = false
    // The channel is opened again, after waits that grow, where the driver's ends; and then the desk's own with it, whose images
    // went with the driver.
    var reopening = false
    while true {
    var client = DisplayDeviceIPC.DisplayClient(channel: Handle(raw: raw))
    while true {
      let all = (try? client.outputs()) ?? []
      if reopening {
        // No answer to the desk's own connection: the driver has ended again.
        guard let own = try? ns.connect(path) else { break }
        let raw = own.release()
        state.lock.withLock {
          if sink.reopened(channel: raw, all) {
            state.outputsReplaced(width: sink.width, height: sink.height)
          }
        }
        reopening = false
      }
      preferModes(&client, sink, all, &monitors)
      let now = all.filter { $0.enabled }.map { "\($0.id) \($0.width)x\($0.height)" }
      let resized = state.lock.withLock { () -> Bool in
        if told {
          sink.changes += 1
          sink.now = now.joined(separator: ", ")
        }
        let resized = sink.reattach(all)
        state.clock.mode(refresh: sink.refresh, now: Clock.monotonic())
        guard resized else { return false }
        state.outputsReplaced(width: sink.width, height: sink.height)
        return true
      }
      if told || resized {
        print("radharc: the outputs changed: \(now.isEmpty ? "none" : now.joined(separator: ", "))"
          + (resized ? "; the desk is \(sink.width)x\(sink.height)" : ""))
      }
      var ended = false
      while true {
        guard let e = try? client.nextEvent() else {
          ended = true
          break
        }
        backoff.reset()
        if case .outputsChanged = e { break }
      }
      told = true
      if ended { break }
    }
    print("radharc: the display driver's events ended")
    while true {
      sleep(until: Clock.monotonic() + backoff.next())
      if let again = try? ns.connect(path) {
        raw = again.release()
        break
      }
    }
    reopening = true
    print("radharc: the display driver's events again")
    }
  }.release()
}
