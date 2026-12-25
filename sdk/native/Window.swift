// SPDX-License-Identifier: BSD-3-Clause

// Windows, surfaces and frames (sdk(2)): a client of Radharc (RadharcIPC).
// Each window is its own session; its configures and frames arrive there
// as events, its input on a ring of its own with a Signal for its
// doorbell, both watched by the loop's Wait_Set. A CPU surface is one of
// two images in Memory Radharc reads, each with a fence: an acquire
// counter the SDK raises at present and a release counter Radharc raises
// once a later present stops reading it. Frames: Radharc answers each latched present
// with a `frame` (when it was shown, the next vblank); a frame asked for
// with no present in flight is the loop's own, at the next vblank it
// estimates from the last (at once, before the first).
//
// Crash survival: the SDK keeps what Radharc holds of its windows (title,
// size, images, the last present). When Radharc goes, the program carries
// on: presents are kept, frames come from the loop's own estimate, and
// every 20 ms it tries the compositor again; once the launcher has
// restarted it, each window is opened again, its images added and its
// last present replayed, and the program sees one `configure`.

import IPC
import Node
import Radharc
import Sys
import Trace

let frameErrorName = TraceName("frame.error")

public enum WindowError: Error, Equatable {
  /// No compositor, or it refused the window (why).
  case unavailable(String)
  /// The window was closed, or never existed.
  case unknownWindow
  /// A buffer drawn for an older configuration (never stretched).
  case staleConfig
  /// Radharc has no credit for another present: the last one has not been shown yet.
  case noCredit
  /// The compositor or the kernel failed (the status, or the window's error).
  case system(Int32)
}

extension WindowError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .unavailable(let why): "no window: \(why)"
    case .unknownWindow: "the window was closed, or never existed"
    case .staleConfig: "the buffer was drawn for an older configuration"
    case .noCredit: "the last present has not been shown yet"
    case .system(let e): "the compositor or the kernel failed (\(e))"
    }
  }
}

/// A Status as the SDK's errors carry it.
func code(_ s: Status) -> Int32 { Int32(bitPattern: s.rawValue) }

/// A buffer: an image Radharc knows by `image`.
@safe final class NativeBuffer {
  let image: UInt32
  let vmo: Handle
  /// Nil for an image whose pixels the program draws elsewhere (the GPU's, `addImage`): the SDK never reads them.
  let mapping: Mapping?
  /// Where `mapping` is (nil: not mapped).
  let address: UnsafeMutableRawPointer?
  /// How Radharc reads the pixels' top byte, if not as opaque (`tagImage`).
  var alpha: RadharcIPC.PixelAlpha = .opaque
  /// Word 0 the acquire counter, which the SDK raises to the present's number once the image is drawn; word 1 the release
  /// counter, which Radharc raises once it reads the image no more.
  let fence: Counter
  let width: Int
  let height: Int
  let stride: Int
  /// The last present that used it (0: never), and its place in the
  /// window's presents, for `age`.
  var number: Int64 = 0
  var presented: UInt32 = 0

  init(image: UInt32, vmo: consuming Handle, mapping: consuming Mapping?, fence: consuming Counter, width: Int, height: Int,
       stride: Int)
  {
    self.image = image
    self.vmo = vmo
    unsafe self.address = mapping?.address
    self.mapping = mapping
    self.fence = fence
    self.width = width
    self.height = height
    self.stride = stride
  }

  /// Radharc reads it no more.
  var free: Bool { number == 0 || fence.read(1) >= number }

  /// Raises word `index` of the fence to `value` (counters only add, D25).
  func raise(_ index: Int, to value: Int64) {
    let now = fence.read(index)
    if value > now { try? fence.add(value - now, index: index) }
  }

  /// Gives it to a window of Radharc's under its id.
  func add(to client: inout RadharcIPC.WindowClient) -> Bool {
    guard let v = try? vmo.duplicate(windowImageRights(vmo)), let theirs = try? fence.duplicate() else { return false }
    var memory: Handle?, signal: Handle?
    theirs.take(memory: &memory, signal: &signal)
    guard let m = memory.take(), let s = signal.take(),
      (try? client.addImage(id: image, vmo: v, width: UInt32(width), height: UInt32(height), stride: UInt32(stride / 4),
                            fence: m, signal: s)) != nil
    else { return false }
    if alpha != .opaque { try? client.tagImage(id: image, tag: RadharcIPC.PixelTag(alpha: alpha)) }
    return true
  }

  /// Nothing reads it (Radharc went, or never had it).
  func markFree() { if number != 0 { raise(1, to: number) } }
}

/// What Radharc is given of the memory of a window's image: to map it for reading, no more. Only for memory that no mapping caches, a GPU's,
/// is it given the right to write too: Radharc's GPU samples that where it lies, and a device is attached to memory only by a handle that may write it.
/// Public only for compose-test's check of it (the build has no package names); `addImage` applies it, and no program needs to.
public func windowImageRights(_ memory: borrowing Handle) -> Rights {
  (try? Memory.isUncached(memory)) ?? false ? Rights.mapRead | Rights.mapWrite | Rights.grant : Rights.mapRead | Rights.grant
}

/// A window's input ring, mapped (its Memory's handle closes with that), and its doorbell.
final class NativeInput {
  let mapping: Mapping
  var ring: InputConsumer
  let doorbell: Handle
  init?(memory: consuming Handle, doorbell: consuming Handle) {
    guard let mapping = try? Mapping(shared: memory, length: UInt64(WindowInput.memoryBytes)),
      let ring = unsafe InputConsumer(attaching: mapping.address, size: WindowInput.size)
    else { return nil }
    self.mapping = mapping
    self.ring = ring
    self.doorbell = doorbell
  }
}

final class NativeWindow {
  let id: WindowID
  let slot: Int
  var title: String
  var client: RadharcIPC.WindowClient
  /// Its events read, for Radharc to be told of (D213).
  var reader = EventReader()
  var input: NativeInput
  /// Open in the current compositor (false while it's gone).
  var connected = true
  /// Its session has ended (Radharc closed it, or went), and the loop hasn't acted on it yet.
  var ended = false
  var config: Configure
  /// The configure in force and the scale Radharc last told of (D203): `config` is what they come to.
  var units: WindowUnits
  /// The program has been given a configure (it is among the loop's events): one that changes is given again.
  var told = false
  var buffers: [NativeBuffer] = []
  /// Images the program drew elsewhere and gave (`Loop.addImage`), by their image number.
  var external: [NativeBuffer] = []
  var nextImage: UInt32 = 1
  /// The last buffer presented, replayed to a restarted compositor.
  var shown: NativeBuffer?
  var number: Int64 = 0
  var presents: UInt32 = 0
  /// A present Radharc hasn't answered with a frame.
  var inFlight = false
  var frameRequested = false
  /// When the loop's own frame comes, if it owes one.
  var frameDue: Deadline?
  var lastVblank: Int64?
  var period: Int64?
  var presentedAt: Deadline?
  var frameSeq: UInt64 = 0
  /// What it asked of Radharc, replayed to a restarted compositor.
  var fullscreen = false
  var mailbox = false
  var limits: (flags: UInt32, minWidth: UInt32, minHeight: UInt32)?
  var placedAt: (x: Int32, y: Int32)?
  var desktop = false
  var panel = false
  var app = ""
  /// The clock Radharc draws in it (D114): its area and hours; nil, none.
  var clock: (area: RadharcIPC.Area, hours24: Bool)?
  /// It asked where its menu bar goes (`menuBarPlace`), and where that is.
  var hearsBar = false
  var barPlace: MenuBarPlace?
  /// A popup of another window: not reopened with a restarted compositor
  /// (its owner's is new); its program opens another.
  var isPopup = false

  /// The target of the last frame event, and of the present drawn for it
  /// (its number): the frame error is when that present reached the glass
  /// against it.
  var lastTarget: Deadline?
  var presentTarget: (number: Int64, target: Deadline)?
  var pointer = (x: 0.0, y: 0.0)
  /// The keys (by usage) and pointer buttons (by code) the window has been told are down, so that Radharc's
  /// `lost` (events dropped, or the prompt or the lock took the input) ends each, as a release would.
  var heldKeys: [(code: UInt16, key: Key)] = []
  var heldButtons: [UInt16] = []

  init(id: WindowID, slot: Int, title: String, client: consuming RadharcIPC.WindowClient, input: NativeInput,
       units: WindowUnits)
  {
    self.id = id
    self.slot = slot
    self.title = title
    self.client = client
    self.input = input
    self.units = units
    config = configure(units)
  }

  /// Has the loop's Wait_Set watch its session and its doorbell, and says
  /// on the ring that it sleeps, so that Radharc rings (taking what came
  /// before).
  func bind(loop: inout Loop) throws(Status) {
    try client.connection.attach()
    try WaitSet.watch(loop.set, client.connection.signal, mask: IPCSession.readable | IPCSession.ended,
                      cookie: Loop.channelKeys + UInt64(slot))
    do throws(Status) { try WaitSet.watch(loop.set, input.doorbell, mask: 1, cookie: Loop.inputKeys + UInt64(slot)) } catch {
      unbind(loop.set)
      throw error
    }
    drainInput(loop: &loop)
  }

  func unbind(_ set: borrowing Handle) {
    try? WaitSet.watch(set, client.connection.signal, mask: 0, cookie: Loop.channelKeys + UInt64(slot))
    try? WaitSet.watch(set, input.doorbell, mask: 0, cookie: Loop.inputKeys + UInt64(slot))
  }

  /// Everything on the ring, until it is empty with the sleep said.
  func drainInput(loop: inout Loop) {
    while true {
      while let e = input.ring.pop() { deliver(e, loop: &loop) }
      if input.ring.prepareSleep() { break }
    }
  }

  func deliver(_ e: InputEvent, loop: inout Loop) {
    var m: Modifiers = []
    if e.modifiers & InputEvent.Modifier.shift != 0 { m.insert(.shift) }
    if e.modifiers & InputEvent.Modifier.control != 0 { m.insert(.control) }
    if e.modifiers & InputEvent.Modifier.alt != 0 { m.insert(.alt) }
    if e.modifiers & InputEvent.Modifier.superKey != 0 { m.insert(.super) }
    if e.modifiers & InputEvent.Modifier.capsLock != 0 { m.insert(.capsLock) }
    func button(_ code: UInt16) -> PointerButton {
      switch code {
      case 1: .left
      case 2: .right
      case 3: .middle
      default: .other(UInt32(code))
      }
    }
    switch e.kind {
    case .keyDown, .keyUp:
      let key = Key(usage: KeyUsage(rawValue: e.code), modifiers: m, character: e.character,
                    isRepeat: e.flags & InputEvent.isRepeat != 0,
                    time: e.time > 0 ? Deadline(ns: UInt64(e.time)) : nil, typed: UInt32(clamping: e.ax))
      heldKeys.removeAll { $0.code == e.code }
      if e.kind == .keyDown { heldKeys.append((e.code, key)) }
      loop.append(e.kind == .keyDown ? .keyDown(key) : .keyUp(key), window: id)
    case .pointerAbsolute, .pointerMotion:
      pointer = (Double(e.x), Double(e.y))
      loop.append(.pointer(Pointer(action: .motion, x: pointer.x, y: pointer.y, modifiers: m)), window: id)
    case .buttonDown, .buttonUp:
      heldButtons.removeAll { $0 == e.code }
      if e.kind == .buttonDown { heldButtons.append(e.code) }
      let action: Pointer.Action = e.kind == .buttonDown ? .down(button(e.code)) : .up(button(e.code))
      loop.append(.pointer(Pointer(action: action, x: pointer.x, y: pointer.y, modifiers: m)), window: id)
    case .lost:
      // Nothing is held: each key and button the window thinks is down comes up, which ends a drag of its own.
      let keys = heldKeys, buttons = heldButtons
      heldKeys = []
      heldButtons = []
      for k in keys { loop.append(.keyUp(k.key), window: id) }
      for b in buttons {
        loop.append(.pointer(Pointer(action: .up(button(b)), x: pointer.x, y: pointer.y, modifiers: m)), window: id)
      }
    case .wheel:
      // A notch is 10 points; Radharc's is positive up, the SDK's down.
      let sx = Double(e.x), sy = -Double(e.y)
      loop.append(.wheel(Wheel(dx: sx * 10, dy: sy * 10, stepsX: sx, stepsY: sy, modifiers: m)), window: id)
    }
  }
}

/// The connection to the compositor.
final class CompositorLink {
  var client: RadharcIPC.CompositorClient
  init(_ client: consuming RadharcIPC.CompositorClient) { self.client = client }
  /// Whether the compositor is gone: it answers no call.
  var closed: Bool { (try? client.screen()) == nil }
}

/// What the SDK makes of a configure: logical points and the scale where Radharc told them (D203: the `scaling`
/// for its sequence), else the buffer's pixels at 1×, as a Radharc before 14 configures.
func configure(_ w: WindowUnits) -> Configure {
  let u = w.units
  return Configure(width: Int32(u.width), height: Int32(u.height), pixelWidth: Int32(u.pixelWidth),
                   pixelHeight: Int32(u.pixelHeight), scale: UInt32(u.scale), configSeq: w.configure.seq, focused: w.configure.focused)
}

extension NativeWindow {
  /// `v` logical points at this window's scale, in whole device pixels (at least one for a length that isn't zero).
  func device(_ v: Int32) -> Int32 { Int32(UIScale.device(Int(v), Int(config.scale))) }


  /// A logical area as device pixels, at this window's scale: each length rounded to whole pixels.
  func device(_ a: RadharcIPC.Area) -> RadharcIPC.Area {
    RadharcIPC.Area(x: device(a.x), y: device(a.y), width: device(a.width), height: device(a.height))
  }
}

/// What Radharc said of a menu bar's place: nil, in the window (or it said nothing: one before 19).
func barPlace(_ p: RadharcIPC.MenuBarPlace?) -> MenuBarPlace? {
  guard let p, p.height > 0 else { return nil }
  return MenuBarPlace(height: Int32(p.height), width: Int32(p.width), screenHeight: Int32(p.screenHeight))
}

/// Every window, and the compositor.
final class WindowSystem {
  static let path = "/svc/windows/compositor"
  static let retry: UInt64 = 20_000_000
  var link: CompositorLink?
  var slots: [NativeWindow?] = []
  var generation: UInt32 = 0
  /// The compositor went: when to try it again.
  var lost = false
  var retryAt: Deadline?
  /// Times it has been reopened.
  var reconnections = 0

  init(link: CompositorLink) { self.link = link }

  func window(_ id: WindowID) -> NativeWindow? {
    guard id.index >= 1, Int(id.index) <= slots.count, let w = slots[Int(id.index) - 1], w.id == id else { return nil }
    return w
  }

  /// A window opened in Radharc, in a free slot, bound to the loop. `owned`: a popup's size in points and its owner's scale,
  /// which is its own.
  func adopt(_ opened: consuming RadharcIPC.Opened, title: String, popup: Bool, owned: (width: UInt32, height: UInt32, scale: UInt32)? = nil,
             loop: inout Loop) throws(WindowError) -> WindowID
  {
    var window: Handle?, memory: Handle?, bell: Handle?
    let first = opened.take(window: &window, input: &memory, doorbell: &bell)
    guard let channel = window.take(), let ring = memory.take(), let doorbell = bell.take(),
      let input = NativeInput(memory: ring, doorbell: doorbell)
    else { throw .system(code(.noMemory)) }
    let client = RadharcIPC.WindowClient(channel: channel)
    let slot = slots.firstIndex { $0 == nil } ?? slots.count
    if slot == slots.count { slots.append(nil) }
    generation &+= 1
    let id = WindowID(index: UInt32(slot + 1), generation: generation)
    let w = NativeWindow(id: id, slot: slot, title: title, client: client, input: input,
                         units: WindowUnits(first, scale: owned?.scale, width: owned?.width ?? 0, height: owned?.height ?? 0))
    w.isPopup = popup
    slots[slot] = w
    // Draw at the output's scale (D203): the scaling of this first configure is an event, which may come after the call does;
    // then the program is given the configure again. A Radharc before 14 refuses it, and the window is configured in pixels as it was.
    try? w.client.acceptScaling()
    drainEvents(w, loop: &loop)
    loop.append(.configure(w.config), window: id)
    w.told = true
    do throws(Status) { try w.bind(loop: &loop) } catch {
      // Past what the loop can wait for: said, not a window that hears nothing.
      slots[slot] = nil
      throw .system(code(error))
    }
    return id
  }

  /// The earliest frame the loop owes, or try at the compositor.
  func nextFrameDue() -> Deadline? {
    var due: Deadline? = lost ? retryAt : nil
    for case let w? in slots where w.frameRequested && !w.inFlight {
      if let d = w.frameDue { due = due.map { min($0, d) } ?? d }
    }
    return due
  }

  func emitDueFrames(loop: inout Loop) {
    let now = Deadline.now
    for case let w? in slots where w.frameRequested && !w.inFlight {
      guard let due = w.frameDue, due <= now else { continue }
      emitFrame(w, target: idleTarget(w), loop: &loop)
    }
  }

  func emitFrame(_ w: NativeWindow, target: Deadline, estimated: Bool = true, loop: inout Loop) {
    w.frameRequested = false
    w.frameDue = nil
    w.frameSeq += 1
    w.lastTarget = target
    let refresh = w.period.map { Duration.nanoseconds($0) }
    loop.append(.frame(Frame(frameSeq: w.frameSeq, target: target, presentedAt: w.presentedAt, refresh: refresh,
                             estimated: estimated)), window: w.id)
  }

  /// The next vblank after now, from the last one Radharc named. A frame
  /// asked for while none is in flight is drawn at once (a key's glyph
  /// shouldn't wait for a vblank to start), for the next vblank there's
  /// still time to make: Radharc latches before each, so one closer than
  /// 5 ms is the one after.
  func idleTarget(_ w: NativeWindow) -> Deadline {
    let v = nextVblank(w)
    guard let p = w.period, p > 0 else { return v }
    return Int64(v.ns) - Int64(Deadline.now.ns) < 5_000_000 ? Deadline(ns: v.ns &+ UInt64(p)) : v
  }

  func nextVblank(_ w: NativeWindow) -> Deadline {
    let now = Deadline.now
    guard let v = w.lastVblank, let p = w.period, p > 0 else { return now }
    let n = Int64(now.ns) > v ? (Int64(now.ns) - v) / p + 1 : 1
    return Deadline(ns: UInt64(v + n * p))
  }

  /// The window's session has events, or has ended.
  func channelReady(slot: Int, loop: inout Loop) {
    guard slot < slots.count, let w = slots[slot], w.connected else { return }
    drainEvents(w, loop: &loop)
    takeEnded(loop: &loop)
  }

  /// The windows whose sessions have ended.
  func takeEnded(loop: inout Loop) {
    for case let w? in slots where w.connected && w.ended {
      // The compositor went with it: carry on, and open it again later.
      if link?.closed ?? true {
        lose(loop: &loop)
        return
      }
      // Radharc closed it (its owner's, for a popup).
      w.unbind(loop.set)
      w.connected = false
      loop.append(.close, window: w.id)
    }
  }

  /// Its doorbell rang.
  func inputReady(slot: Int, loop: inout Loop) {
    guard slot < slots.count, let w = slots[slot], w.connected else { return }
    _ = try? Signal.wait(w.input.doorbell, mask: 1, deadline: 1)
    w.input.ring.endSleep()
    w.drainInput(loop: &loop)
  }

  /// The compositor is gone. Every window keeps its state; nothing reads
  /// the buffers now but the last shown, kept to replay; frames come from
  /// the loop until it's back.
  func lose(loop: inout Loop) {
    guard !lost else { return }
    lost = true
    link = nil
    retryAt = Deadline(ns: Deadline.now.ns + Self.retry)
    for case let w? in slots where w.connected {
      w.connected = false
      w.unbind(loop.set)
      for b in w.buffers + w.external where b !== w.shown { b.markFree() }
      w.inFlight = false
      // (While the compositor's away the loop paces frames by the vblank
      // it knew: at once would spin a program that draws every frame.)
      if w.frameRequested { w.frameDue = nextVblank(w) }
    }
  }

  /// Tries the compositor again if it's time: each window opened again with
  /// its images and its last present; a popup is closed.
  func reconnectIfDue(loop: inout Loop) {
    guard lost, let at = retryAt, at <= Deadline.now else { return }
    retryAt = Deadline(ns: Deadline.now.ns + Self.retry)
    if link == nil || link!.closed {
      guard let ns = NativeProcess.namespace, let channel = try? ns.connect(Self.path) else { return }
      link = CompositorLink(RadharcIPC.CompositorClient(channel: channel))
    }
    for case let w? in slots where !w.connected && !w.isPopup {
      guard reopen(w, loop: &loop) else { return }
    }
    for case let w? in slots where !w.connected && w.isPopup { loop.append(.close, window: w.id) }
    lost = false
    retryAt = nil
    reconnections += 1
  }

  func reopen(_ w: NativeWindow, loop: inout Loop) -> Bool {
    guard let link else { return false }
    let opened: RadharcIPC.Opened
    do {
      opened = try link.client.open(title: w.title, width: UInt32(w.config.width), height: UInt32(w.config.height))
    } catch {
      return false
    }
    var window: Handle?, memory: Handle?, bell: Handle?
    let first = opened.take(window: &window, input: &memory, doorbell: &bell)
    guard let channel = window.take(), let ring = memory.take(), let doorbell = bell.take(),
      let input = NativeInput(memory: ring, doorbell: doorbell)
    else { return false }
    var client = RadharcIPC.WindowClient(channel: channel)
    for b in w.buffers + w.external {
      guard b.add(to: &client) else { return false }
    }
    if w.fullscreen { try? client.setFullscreen(true) }
    if w.mailbox { try? client.setPresentMode(.mailbox) }
    if let l = w.limits { try? client.setLimits(flags: l.flags, minWidth: l.minWidth, minHeight: l.minHeight) }
    if w.desktop { try? client.setRole(.desktop) }
    if w.panel { try? client.setPanel(true) }
    if !w.app.isEmpty { try? client.setApp(w.app) }
    if let c = w.clock { try? client.showClock(area: c.area, hours24: c.hours24) }
    if let at = w.placedAt { try? client.place(x: at.x, y: at.y) }
    if w.hearsBar {
      let place = barPlace(try? client.acceptMenuBarPlace())
      if place != w.barPlace { loop.append(.menuBarPlace(place), window: w.id) }
      w.barPlace = place
    }
    w.client = client
    w.input = input
    w.connected = true
    w.ended = false
    // Its last present again, for the new configure: shown at its own size.
    w.inFlight = false
    if let b = w.shown {
      let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(b.width), height: Int32(b.height))
      if (try? w.client.present(seq: first.seq, width: UInt32(b.width), height: UInt32(b.height),
                                layers: [RadharcIPC.Layer(image: b.image, color: 0, area: all)], damage: [],
                                acquire: b.number, number: b.number)) != nil
      {
        w.inFlight = b.number == w.number
      }
    }
    if !w.inFlight && w.frameRequested { w.frameDue = Deadline.now } else if w.inFlight { w.frameDue = nil }
    w.units = WindowUnits(first)
    w.config = configure(w.units)
    w.told = false
    try? w.client.acceptScaling()
    drainEvents(w, loop: &loop)
    loop.append(.configure(w.config), window: w.id)
    w.told = true
    guard (try? w.bind(loop: &loop)) != nil else {
      w.connected = false
      return false
    }
    return true
  }

  /// The window's configures and frames, including those its own calls
  /// brought (whose signal is then taken). Notes whether the session has
  /// ended.
  func drainEvents(_ w: NativeWindow, loop: inout Loop) {
    while true {
      let e: RadharcIPC.WindowEvent
      do throws(IPCError<Never>) { e = try w.client.nextEvent(deadline: 0) } catch {
        // (An event that can't be read is dropped.)
        guard case .transport(let s) = error else { continue }
        if s != .timedOut { w.ended = true }
        return
      }
      if let n = w.reader.read() { try? w.client.heard(events: n) }
      switch e {
      case .scaling(let s):
        // Before its configure; or, answering `acceptScaling`, the one in force, which the program may have been given already.
        if w.units.take(s) {
          w.config = configure(w.units)
          if w.told { loop.append(.configure(w.config), window: w.id) }
        }
      case .configure(let c):
        w.units.take(c)
        w.config = configure(w.units)
        loop.append(.configure(w.config), window: w.id)
      case .closeRequested:
        // Its close box: the program decides.
        loop.append(.close, window: w.id)
      case .menuBarPlace(let p):
        w.barPlace = barPlace(p)
        loop.append(.menuBarPlace(w.barPlace), window: w.id)
      case .viewGone(let id):
        loop.append(.viewGone(id), window: w.id)
      case .dragOver(let types, let x, let y): loop.append(.dragOver(types: types, x: Double(x), y: Double(y)), window: w.id)
      case .dragLeft: loop.append(.dragLeft, window: w.id)
      case .drop(let types, let x, let y): loop.append(.drop(types: types, x: Double(x), y: Double(y)), window: w.id)
      case .dragEnded(let dropped): loop.append(.dragEnded(dropped: dropped), window: w.id)
      case .chosen(let chosen): loop.append(.chosen(chosen), window: w.id)
      case .moved(let x, let y):
        guard w.placedAt.map({ $0 != (x, y) }) ?? true else { continue }
        w.placedAt = (x, y)
        loop.append(.moved(x: x, y: y), window: w.id)
      case .frame(let f):
        guard f.presented == w.number else { continue }
        w.inFlight = false
        w.lastVblank = f.vblank
        w.period = f.target - f.vblank
        w.presentedAt = Deadline(ns: UInt64(max(0, f.presentedAt)))
        if let p = w.presentTarget, p.number == f.presented {
          Trace.counter(frameErrorName, f.presentedAt &- Int64(p.target.ns), .frame)
          w.presentTarget = nil
        }
        // Radharc's target is the vblank after the one it latched at; if
        // composing took longer than that, the next to come.
        let target = Deadline(ns: UInt64(max(0, f.target)))
        if w.frameRequested {
          emitFrame(w, target: target > Deadline.now ? target : nextVblank(w), estimated: false, loop: &loop)
        }
      }
    }
  }

  /// Two buffers of the configured size, made again when it changes.
  func ensureBuffers(_ w: NativeWindow) -> Bool {
    let width = Int(w.config.pixelWidth), height = Int(w.config.pixelHeight)
    if w.buffers.count == 2 && w.buffers[0].width == width && w.buffers[0].height == height { return true }
    guard w.connected else { return false }
    for b in w.buffers { try? w.client.removeImage(id: b.image) }
    w.buffers = []
    w.shown = nil
    for _ in 0..<2 {
      do throws(Status) {
        let bytes = width * height * 4
        let vmo = try Memory.create(pages: UInt64((bytes + 4095) / 4096))
        let mapping = try Mapping(vmo, length: UInt64(bytes))
        // Each page written once now: their faults come here, at the
        // window's first frame, not in a later frame's latency (a key's).
        for page in stride(from: 0, to: bytes, by: 4096) {
          unsafe mapping.address.storeBytes(of: 0, toByteOffset: page, as: UInt8.self)
        }
        let fence = try Counter.create()
        let image = w.nextImage
        w.nextImage += 1
        let b = NativeBuffer(image: image, vmo: vmo, mapping: mapping, fence: fence, width: width, height: height, stride: width * 4)
        guard b.add(to: &w.client) else { return false }
        w.buffers.append(b)
      } catch {
        return false
      }
    }
    return true
  }
}

extension Loop {
  /// The window system, connected the first time.
  mutating func windowSystem() throws(WindowError) -> WindowSystem {
    if let windows { return windows }
    guard let ns = NativeProcess.namespace, let channel = try? ns.connect(WindowSystem.path) else {
      throw .unavailable("no compositor at \(WindowSystem.path)")
    }
    let system = WindowSystem(link: CompositorLink(RadharcIPC.CompositorClient(channel: channel)))
    windows = system
    return system
  }

  /// Opens a window `width` by `height` points; its first configure comes
  /// as an event.
  public mutating func openWindow(_ title: String, width: Int32, height: Int32) throws(WindowError) -> WindowID {
    let system = try windowSystem()
    guard let link = system.link, !system.lost else { throw .unavailable("the compositor is restarting") }
    let opened: RadharcIPC.Opened
    do { opened = try link.client.open(title: title, width: UInt32(width), height: UInt32(height)) } catch {
      if case .remote(let e) = error { throw .unavailable("the compositor refused the window (\(e.rawValue))") }
      throw .unavailable("the compositor failed")
    }
    return try system.adopt(opened, title: title, popup: false, loop: &self)
  }

  /// Opens a popup of window `owner` (a menu's own surface): `width` by
  /// `height` at (x, y) in its content, above every window, following it;
  /// a press in it keeps the owner focused. Its first configure comes as
  /// an event, its input as a window's. Closed when its owner is.
  public mutating func openPopup(_ owner: WindowID, _ title: String, x: Int32, y: Int32, width: Int32, height: Int32)
    throws(WindowError) -> WindowID
  {
    guard let system = windows, let o = system.window(owner), o.connected, !system.lost else {
      throw .unavailable("no compositor for a popup")
    }
    let opened: RadharcIPC.Opened
    do {
      // Points in the owner's content; the compositor places and sizes in device pixels (D203).
      opened = try o.client.openPopup(title: title, x: o.device(x), y: o.device(y), width: UInt32(o.device(width)),
                                      height: UInt32(o.device(height)))
    } catch {
      if case .remote(let e) = error { throw .unavailable("the compositor refused the popup (\(e.rawValue))") }
      throw .unavailable("the compositor failed")
    }
    return try system.adopt(opened, title: title, popup: true,
                            owned: (UInt32(max(width, 0)), UInt32(max(height, 0)), o.config.scale), loop: &self)
  }

  /// Where window `id`'s menu bar goes, for a program that draws it there: nil, in its own content, else at the top of the
  /// screen (`openMenuBar`). From now on a change of it comes as `.menuBarPlace`.
  public mutating func menuBarPlace(_ id: WindowID) -> MenuBarPlace? {
    guard let system = windows, let w = system.window(id), w.connected, !w.isPopup else { return nil }
    if !w.hearsBar {
      w.hearsBar = true
      w.barPlace = barPlace(try? w.client.acceptMenuBarPlace())
      system.drainEvents(w, loop: &self)
    }
    return w.barPlace
  }

  /// Opens window `owner`'s menu bar at the top of the screen, where the compositor places and sizes it, and shows it while
  /// `owner` has the focus. It takes popups as a window does, for its menus. Its first configure comes as an event; it
  /// closes as a popup does, and with its owner.
  public mutating func openMenuBar(_ owner: WindowID, _ title: String) throws(WindowError) -> WindowID {
    guard let system = windows, let o = system.window(owner), o.connected, !system.lost, let place = o.barPlace else {
      throw .unavailable("no place for a menu bar")
    }
    let opened: RadharcIPC.Opened
    do { opened = try o.client.openMenuBar(title: title) } catch {
      if case .remote(let e) = error { throw .unavailable("the compositor refused the menu bar (\(e.rawValue))") }
      throw .unavailable("the compositor failed")
    }
    return try system.adopt(opened, title: title, popup: true,
                            owned: (UInt32(max(place.width, 0)), UInt32(max(place.height, 0)), o.config.scale), loop: &self)
  }

  /// Opens a view `width` by `height` points: a window shown only where
  /// another embeds its token (`viewToken`, then the other's `embed`), its
  /// input the pointer over it there. Its first configure comes as an
  /// event. A restarted compositor doesn't reopen it, as it doesn't a
  /// popup: its token was the old one's; it closes.
  public mutating func openView(_ title: String, width: Int32, height: Int32) throws(WindowError) -> WindowID {
    let system = try windowSystem()
    guard let link = system.link, !system.lost else { throw .unavailable("the compositor is restarting") }
    let v: RadharcIPC.Opened
    do { v = try link.client.openView(title: title, width: UInt32(width), height: UInt32(height)) } catch {
      if case .remote(let e) = error { throw .unavailable("the compositor refused the view (\(e.rawValue))") }
      throw .unavailable("the compositor failed")
    }
    return try system.adopt(v, title: title, popup: true, loop: &self)
  }

  /// View `id`'s token, for the window that will show it; nil for a window
  /// that isn't a view. It tells its holder nothing of the view's input.
  public mutating func viewToken(_ id: WindowID) -> Handle? {
    guard let system = windows, let w = system.window(id), w.connected else { return nil }
    defer { system.drainEvents(w, loop: &self) }
    return try? w.client.viewToken()
  }

  /// Shows the view whose token this is in window `host`'s content at
  /// (x, y), `width` by `height` points, as its embedding `id`; the view
  /// is configured for the area. `placeEmbedding` moves or sizes it after.
  public mutating func embed(_ host: WindowID, token: consuming Handle, id: UInt32, x: Int32, y: Int32, width: Int32,
                             height: Int32) throws(WindowError)
  {
    guard let system = windows, let w = system.window(host), w.connected else { throw .unknownWindow }
    do { try w.client.embed(token, id: id, area: w.device(RadharcIPC.Area(x: x, y: y, width: width, height: height))) } catch {
      throw .unavailable("the compositor refused the view")
    }
    system.drainEvents(w, loop: &self)
  }

  /// Window `host`'s embedding `id` moved or sized.
  public mutating func placeEmbedding(_ host: WindowID, id: UInt32, x: Int32, y: Int32, width: Int32, height: Int32)
    throws(WindowError)
  {
    guard let system = windows, let w = system.window(host), w.connected else { throw .unknownWindow }
    do { try w.client.placeEmbedding(id: id, area: w.device(RadharcIPC.Area(x: x, y: y, width: width, height: height))) } catch {
      throw .unavailable("the compositor has no such embedding")
    }
    system.drainEvents(w, loop: &self)
  }

  /// The file chooser, for window `id`: a file of `types` (MIME types;
  /// none: any) to open, or one to save, `name` suggested. Radharc shows it
  /// on the trusted path, and what comes back is `.chosen(true)` (then
  /// `takeChosen` takes a confined channel to the file, never its path) or
  /// `.chosen(false)` if cancelled.
  public mutating func choose(_ id: WindowID, save: Bool = false, types: [String] = [], name: String = "")
    throws(WindowError)
  {
    guard let system = windows, let w = system.window(id), w.connected else { throw .unknownWindow }
    do { try w.client.choose(mode: save ? .save : .open, types: types, name: name) } catch {
      if case .remote(.unavailable) = error { throw .unavailable("the file chooser isn't there yet") }
      throw .unavailable("the compositor failed")
    }
    system.drainEvents(w, loop: &self)
  }

  /// Takes the channel to the file the user chose for window `id`, once
  /// `.chosen(true)` has arrived: a confined `FsIPC.File` channel, read-only
  /// for an open and writable for a save.
  public mutating func takeChosen(_ id: WindowID) -> Handle? {
    guard let system = windows, let w = system.window(id), w.connected else { return nil }
    defer { system.drainEvents(w, loop: &self) }
    return try? w.client.takeChosen()
  }

  /// Adopts a view already opened in Radharc (Tracker's chooser view,
  /// opened by Radharc for the trusted prompt).
  public mutating func adoptView(_ opened: consuming RadharcIPC.Opened, title: String) throws(WindowError) -> WindowID {
    let system = try windowSystem()
    return try system.adopt(opened, title: title, popup: true, loop: &self)
  }

  /// What window `id` would take of the drag over it (none: nothing): a
  /// release over it then drops.
  public mutating func acceptDrag(_ id: WindowID, types: [String]) {
    guard let system = windows, let w = system.window(id), w.connected else { return }
    try? w.client.acceptDrag(types: types)
    system.drainEvents(w, loop: &self)
  }

  /// Window `host` stops showing its embedding `id`.
  public mutating func unembed(_ host: WindowID, id: UInt32) {
    guard let system = windows, let w = system.window(host), w.connected else { return }
    try? w.client.unembed(id: id)
    system.drainEvents(w, loop: &self)
  }

  /// A popup's place in its owner's content and its size, again.
  public mutating func setPopupArea(_ id: WindowID, x: Int32, y: Int32, width: Int32, height: Int32) {
    guard let system = windows, let w = system.window(id), w.isPopup, w.connected else { return }
    try? w.client.setPopupArea(x: w.device(x), y: w.device(y), width: UInt32(w.device(width)), height: UInt32(w.device(height)))
    system.drainEvents(w, loop: &self)
  }

  public mutating func closeWindow(_ id: WindowID) {
    guard let system = windows, let w = system.window(id) else { return }
    if w.connected { w.unbind(set) }
    system.slots[w.slot] = nil
  }

  /// Asks for the window to fill the screen, undecorated (or not): a
  /// `configure` follows with its size.
  public mutating func setFullscreen(_ id: WindowID, _ on: Bool) {
    guard let system = windows, let w = system.window(id), w.fullscreen != on else { return }
    w.fullscreen = on
    if w.connected { try? w.client.setFullscreen(on) }
    system.drainEvents(w, loop: &self)
  }

  /// Gives the window a new title.
  public mutating func setTitle(_ id: WindowID, _ title: String) {
    guard let system = windows, let w = system.window(id), !w.title.utf8.elementsEqual(title.utf8) else { return }
    w.title = title
    if w.connected { try? w.client.setTitle(title) }
    system.drainEvents(w, loop: &self)
  }

  /// Makes the window a panel (or not): undecorated, above every other
  /// window, where it places itself (Deskbar).
  public mutating func setPanel(_ id: WindowID, _ on: Bool) {
    guard let system = windows, let w = system.window(id), w.panel != on else { return }
    w.panel = on
    if w.connected { try? w.client.setPanel(on) }
    system.drainEvents(w, loop: &self)
  }

  /// Has Radharc draw the time in the window's content at `x`, `y`,
  /// `width` by `height` (D114): right-aligned in the theme's clock style,
  /// in 24 hours or 12, changing each minute with no wakeup of the
  /// program's. An empty area takes it away.
  public mutating func showClock(_ id: WindowID, x: Int32, y: Int32, width: Int32, height: Int32, hours24: Bool) {
    guard let system = windows, let w = system.window(id) else { return }
    let area = w.device(RadharcIPC.Area(x: x, y: y, width: max(0, width), height: max(0, height)))
    if let c = w.clock, c.area == area, c.hours24 == hours24 { return }
    w.clock = area.width > 0 && area.height > 0 ? (area, hours24) : nil
    if w.connected { try? w.client.showClock(area: area, hours24: hours24) }
    system.drainEvents(w, loop: &self)
  }

  /// Says which app the window belongs to, as its user knows it: the
  /// window list carries it.
  public mutating func setApp(_ id: WindowID, _ name: String) {
    guard let system = windows, let w = system.window(id), !w.app.utf8.elementsEqual(name.utf8) else { return }
    w.app = name
    if w.connected { try? w.client.setApp(name) }
    system.drainEvents(w, loop: &self)
  }

  /// The window's id in Radharc's window list (`/svc/windows/windows`,
  /// whose verbs take it): nil while the compositor is gone. A restarted
  /// compositor gives it a new one.
  public mutating func listID(_ id: WindowID) -> UInt32? {
    guard let system = windows, let w = system.window(id), w.connected, let n = try? w.client.listID() else { return nil }
    system.drainEvents(w, loop: &self)
    return n
  }

  /// Places the window: its content's top left at (x, y) on the screen,
  /// kept where its tab can be grabbed; from then on `.moved` says where
  /// the user moves it, the place given included.
  public mutating func placeWindow(_ id: WindowID, x: Int32, y: Int32) {
    guard let system = windows, let w = system.window(id) else { return }
    w.placedAt = nil
    if w.connected { try? w.client.place(x: x, y: y) }
    system.drainEvents(w, loop: &self)
  }

  /// Makes the window the desktop (or not): the screen's size, undecorated,
  /// beneath every other window; a `configure` follows with its size.
  public mutating func setDesktop(_ id: WindowID, _ on: Bool) {
    guard let system = windows, let w = system.window(id), w.desktop != on else { return }
    w.desktop = on
    if w.connected { try? w.client.setRole(on ? .desktop : .normal) }
    system.drainEvents(w, loop: &self)
  }

  /// Asks for one `.frame` event for the window: with Radharc's answer to
  /// the present in flight, or at the next vblank.
  public mutating func requestFrame(_ id: WindowID) {
    guard let system = windows, let w = system.window(id) else { return }
    w.frameRequested = true
    if !w.inFlight { w.frameDue = w.connected ? Deadline.now : system.nextVblank(w) }
  }

  /// A buffer to draw the window's next frame into, at its configured
  /// size; nil while both are still being read.
  public mutating func cpuSurface(_ id: WindowID) -> CPUSurface? {
    guard let system = windows, let w = system.window(id), system.ensureBuffers(w) else { return nil }
    guard let i = w.buffers.firstIndex(where: { $0.free && $0.number != w.number }) ?? w.buffers.firstIndex(where: { $0.free })
    else { return nil }
    let b = w.buffers[i]
    let bytes = b.stride * b.height
    return unsafe CPUSurface(pixels: unsafe UnsafeMutableRawBufferPointer(start: b.address, count: bytes),
                             width: Int32(b.width), height: Int32(b.height), stride: b.stride,
                             age: b.presented == 0 ? 0 : w.presents - b.presented + 1, window: id, buffer: i)
  }

  /// Shows `surface`, drawn for `configSeq`, at the next vblank. `damage`:
  /// the pixels that changed since the last present, if the program knows
  /// (else all of them).
  public mutating func present(_ id: WindowID, _ surface: consuming CPUSurface, configSeq: UInt64,
                               damage: (x: Int32, y: Int32, width: Int32, height: Int32)? = nil) throws(WindowError)
  {
    guard let system = windows, let w = system.window(id) else { throw .unknownWindow }
    let index = surface.buffer
    guard configSeq == w.config.configSeq else { throw .staleConfig }
    guard index < w.buffers.count else { throw .unknownWindow }
    try presentBuffer(system, w, w.buffers[index], configSeq: configSeq, damage: damage)
  }

  /// A present of `b` (one of the window's images), at the next vblank.
  mutating func presentBuffer(_ system: WindowSystem, _ w: NativeWindow, _ b: NativeBuffer, configSeq: UInt64,
                              damage: (x: Int32, y: Int32, width: Int32, height: Int32)?)
    throws(WindowError)
  {
    let number = w.number + 1
    // The image is drawn: the SDK says so on its fence.
    b.raise(0, to: number)
    // Counted once Radharc takes it: one it refuses (no credit, when two
    // frames were asked for before either was drawn) leaves the window as
    // it was, its last present's frame still to come.
    var lost = false
    if w.connected {
      let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(b.width), height: Int32(b.height))
      do {
        try w.client.present(seq: configSeq, width: UInt32(b.width), height: UInt32(b.height),
                             layers: [RadharcIPC.Layer(image: b.image, color: 0, area: all)],
                             damage: damage.map { [RadharcIPC.Area(x: $0.x, y: $0.y, width: $0.width, height: $0.height)] } ?? [],
                             acquire: number, number: number)
      } catch {
        if case .remote(let e) = error { throw e == .noCredit ? .noCredit : .system(Int32(truncatingIfNeeded: e.rawValue)) }
        lost = true
      }
    }
    w.number = number
    w.presents += 1
    if let t = w.lastTarget { w.presentTarget = (w.number, t) }
    b.number = w.number
    b.presented = w.presents
    let previous = w.shown
    w.shown = b
    if w.connected && !lost {
      w.inFlight = true
      w.frameDue = nil
      system.drainEvents(w, loop: &self)
      return
    }
    // The compositor went: kept, like the presents that follow.
    if lost { system.lose(loop: &self) }
    // Kept for the compositor's return; the buffer it replaces is free.
    if let previous, previous !== b { previous.markFree() }
  }

  // MARK: Images the program draws elsewhere

  /// How Radharc reads an image's top byte.
  public enum ImageAlpha: Sendable {
    /// There is none: every pixel is opaque.
    case opaque
    /// The channels are already times alpha.
    case premultiplied
    /// The channels as they are.
    case straight
  }

  /// Gives window `id` an image of `width` by `height` pixels (0x00RRGGBB words, sRGB), `stride` pixels a row, in `vmo`:
  /// pages the program (or its GPU) draws, which the SDK never reads or writes; it keeps a reference of its own to the
  /// VMO. Returns the image's number, for `presentImage`. The pages stay Radharc's to read until the image is `imageIsFree`.
  /// `acquire`: a GPU's timeline as the image's acquire counter; there is no such counter yet, so one given is refused.
  /// The SDK's own is raised as the image is presented.
  public mutating func addImage(_ id: WindowID, vmo: borrowing Handle, width: Int32, height: Int32, stride: Int32,
                                alpha: ImageAlpha = .opaque, acquire: consuming Handle? = nil) throws(WindowError) -> UInt32
  {
    guard let system = windows, let w = system.window(id) else { throw .unknownWindow }
    let timeline = acquire != nil
    _ = consume acquire
    guard !timeline else { throw .system(code(.unsupported)) }
    guard width > 0, height > 0, stride >= width, let mine = try? vmo.duplicate(windowImageRights(vmo)),
      let fence = try? Counter.create()
    else { throw .system(-1) }
    let image = w.nextImage
    w.nextImage += 1
    let b = NativeBuffer(image: image, vmo: mine, mapping: nil, fence: fence, width: Int(width), height: Int(height),
                         stride: Int(stride) * 4)
    b.alpha = switch alpha {
    case .opaque: .opaque
    case .premultiplied: .premultiplied
    case .straight: .straight
    }
    if w.connected {
      guard b.add(to: &w.client) else { throw .system(-1) }
    }
    w.external.append(b)
    return image
  }

  /// Takes the image back from the window (it is read no more once the window's present that used it is gone).
  public mutating func removeImage(_ id: WindowID, image: UInt32) {
    guard let system = windows, let w = system.window(id), let i = w.external.firstIndex(where: { $0.image == image }) else {
      return
    }
    if w.connected { try? w.client.removeImage(id: image) }
    if w.shown === w.external[i] { w.shown = nil }
    w.external.remove(at: i)
  }

  /// Whether Radharc reads image `image` no more: never presented, or a later present has taken its place on the glass.
  public func imageIsFree(_ id: WindowID, image: UInt32) -> Bool {
    guard let system = windows, let w = system.window(id), let b = w.external.first(where: { $0.image == image }) else { return true }
    return b.free
  }

  /// Whether `presentImage` would be taken now: Radharc has a credit for the window (its last present has been shown), the
  /// window presents mailbox, or the compositor is away.
  public func canPresent(_ id: WindowID) -> Bool {
    guard let system = windows, let w = system.window(id) else { return true }
    return !w.connected || !w.inFlight || w.mailbox
  }

  /// How a window's presents reach the screen (radharc(4)).
  public enum PresentMode: Sendable {
    /// Each shown in order, one a vblank: a present waits for the last one's frame (the default).
    case fifo
    /// The newest drawn shown at each vblank: a present drawn replaces those not yet shown, whose images are free
    /// again when it returns, and needs no frame first.
    case mailbox
  }

  /// Sets how window `id`'s presents reach the screen, from its next present on.
  public mutating func setPresentMode(_ id: WindowID, _ mode: PresentMode) {
    guard let system = windows, let w = system.window(id) else { return }
    w.mailbox = mode == .mailbox
    if w.connected { try? w.client.setPresentMode(w.mailbox ? .mailbox : .fifo) }
    system.drainEvents(w, loop: &self)
  }

  /// What a window allows of its frame (`setLimits`).
  public enum WindowFlags {
    /// No edge or corner of its border resizes it.
    public static let notResizable: UInt32 = 1
    /// Its tab has no zoom box.
    public static let notZoomable: UInt32 = 2
  }

  /// Says what window `id` allows: `flags` (`WindowFlags`) and the least its content may be made, in pixels (0: the
  /// system's own least). A Radharc older than protocol 13 refuses the call, and the window keeps its frame as it was.
  public mutating func setLimits(_ id: WindowID, flags: UInt32, minWidth: Int = 0, minHeight: Int = 0) {
    guard let system = windows, let w = system.window(id) else { return }
    let l = (flags: flags, minWidth: UInt32(max(0, minWidth)), minHeight: UInt32(max(0, minHeight)))
    w.limits = l
    if w.connected { try? w.client.setLimits(flags: l.flags, minWidth: l.minWidth, minHeight: l.minHeight) }
    system.drainEvents(w, loop: &self)
  }

  /// Shows image `image` (drawn for `configSeq`) at the next vblank: the work drawing it must be done. `drawnAt` names a
  /// value of a GPU's timeline (`addImage`'s `acquire`), so it is refused. Throws `noCredit` if the window's last present has not been
  /// shown yet.
  public mutating func presentImage(_ id: WindowID, image: UInt32, configSeq: UInt64,
                                    damage: (x: Int32, y: Int32, width: Int32, height: Int32)? = nil, drawnAt: UInt64? = nil)
    throws(WindowError)
  {
    guard let system = windows, let w = system.window(id) else { throw .unknownWindow }
    guard configSeq == w.config.configSeq else { throw .staleConfig }
    guard let b = w.external.first(where: { $0.image == image }) else { throw .unknownWindow }
    guard drawnAt == nil else { throw .system(code(.unsupported)) }
    try presentBuffer(system, w, b, configSeq: configSeq, damage: damage)
  }

  /// The window's current configuration (the last `configure` the loop gave).
  public func windowConfiguration(_ id: WindowID) -> Configure? {
    guard let system = windows, let w = system.window(id) else { return nil }
    return w.config
  }
}
