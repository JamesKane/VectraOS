// SPDX-License-Identifier: BSD-3-Clause

// Kit apps in windows of their own, over Radharc's window protocol (kit(2)): each window's input ring becomes UICore's frame input, a frame is
// built when something happened, drawn on the CPU into one of the window's two images and presented when Radharc has given a credit back.
// The theme is the base theme and the fonts the faces its typefaces name, from /bootfs/lib/fonts.
//
// A session has any number of windows and one loop, on the thread that runs it. The loop waits on each window's channel for a moment and
// looks at the input rings between waits, so an idle app wakes about a hundred times a second (BUGS in kit(2)).

import IPC
import Kit
import Node
import OpenType
import Radharc
import Ring
import Sys
import TextLayout
import Themes

public enum SessionError: Error { case noCompositor, noWindow, noMemory }

/// One window of a session: an app, its runner and its place on the screen.
public final class KitWindow {
  public let app: any App
  public let runner: Runner
  public private(set) var size: (width: Int, height: Int)
  /// Frames built and presents Radharc has shown.
  public private(set) var frames = 0
  public private(set) var presents = 0
  /// Input events looked at.
  public private(set) var events = 0
  /// The user asked to close it (its tab's close box): the app decides, with `session.close`.
  public var onCloseRequested: (() -> Void)?
  /// Moved by the user or placed: its content's top left.
  public var onMoved: ((Int32, Int32) -> Void)?
  public private(set) var focused = false
  func markFocused(_ on: Bool) { focused = on }

  /// The size of the images it draws into: the last configure's, in device pixels.
  public var bufferSize: (width: Int, height: Int) { size }
  /// The output's UI scale it draws at, in 120ths (`scaling`, radharc-window(5)): 120 until Radharc says otherwise.
  public private(set) var scale = 120
  /// Its size in logical pixels, what its app lays out in.
  public var logicalSize: (width: Int, height: Int) { (Int(runner.ui.width), Int(runner.ui.height)) }
  /// Its open menus' popups, one for each level (the first level first).
  public var popupCount: Int { popups.count }
  /// Where each is over the window, in its content's device pixels: x, y, width, height.
  public var popupAreas: [(x: Int, y: Int, width: Int, height: Int)] { popups.map { $0.area } }
  /// Wheel notches and secondary presses that came through its popups' input rings.
  public private(set) var popupWheels = 0
  public private(set) var popupSecondaries = 0
  /// Times its images were made again for a new size.
  public private(set) var reallocations = 0

  var client: RadharcIPC.WindowClient?
  var consumer: InputConsumer?
  var inputMapping: Mapping?
  var images: [Image] = []
  var nextImage: UInt32 = 3
  var next = 0
  var seq: UInt64 = 0
  /// The scalings heard for configures still to come.
  var scalings: [RadharcIPC.Scaling] = []
  var number: Int64 = 0
  var credits = 1
  var due = true
  /// A frame built that changed and isn't drawn yet, for want of a credit.
  var undrawn = false
  var closed = false
  /// A menu's popups: a window of Radharc's each, over the window's own.
  var popups: [Popup] = []
  var noPopups = false
  // What the input ring has said since the last frame.
  var pointer = (x: Float(-1), y: Float(-1))
  var down = false, shift = false, control = false
  var pressed = false, released = false, secondary = false
  var deactivated = false
  var moved = false
  var scroll: Float = 0
  var keys: [KeyPress] = []
  var text = ""

  final class Image {
    let id: UInt32
    let mapping: Mapping
    let fence: Counter
    var drawn: Int64 = 0
    init(id: UInt32, mapping: consuming Mapping, fence: consuming Counter) { self.id = id; self.mapping = mapping; self.fence = fence }
  }

  /// A popup of this window: its channel, its input ring and its own two images, drawn from the window's last frame.
  final class Popup {
    var client: RadharcIPC.WindowClient?
    var consumer: InputConsumer?
    var inputMapping: Mapping?
    var images: [Image] = []
    var nextImage: UInt32 = 3
    var next = 0
    var seq: UInt64 = 0
    var number: Int64 = 0
    var credits = 1
    /// Where it is over the window, in the window's content, and the size its images have (the last configure's).
    var area: (x: Int, y: Int, width: Int, height: Int)
    var size: (width: Int, height: Int)
    var stale = true
    init(area: (x: Int, y: Int, width: Int, height: Int), size: (width: Int, height: Int)) { self.area = area; self.size = size }
  }

  /// Image `id` for `client`, `width` by `height`: its Memory shared, its fence made.
  static func makeImage(_ client: inout RadharcIPC.WindowClient, id: UInt32, width: Int, height: Int) -> Image? {
    let bytes = width * height * 4
    guard bytes > 0, let memory = try? Memory.create(pages: UInt64((bytes + 4095) / 4096)), let map = try? Mapping(memory, length: UInt64(bytes)),
      let fence = try? Counter.create(), let theirs = try? fence.duplicate(), let shared = try? memory.duplicate(Rights.mapRead | Rights.grant)
    else { return nil }
    var fenceMemory: Handle?, fenceSignal: Handle?
    theirs.take(memory: &fenceMemory, signal: &fenceSignal)
    guard let fm = fenceMemory, let fs = fenceSignal,
      (try? client.addImage(id: id, vmo: shared, width: UInt32(width), height: UInt32(height), stride: UInt32(width), fence: fm, signal: fs)) != nil
    else { return nil }
    return Image(id: id, mapping: map, fence: fence)
  }

  init(app: any App, runner: Runner, size: (width: Int, height: Int)) {
    self.app = app
    self.runner = runner
    self.size = size
  }

  /// Where Radharc draws the clock in this window (a panel's), in its content's pixels.
  public func showClock(x: Int32, y: Int32, width: Int32, height: Int32, hours24: Bool) {
    try? client?.showClock(area: RadharcIPC.Area(x: x, y: y, width: width, height: height), hours24: hours24)
  }

  /// Asks for a frame at the next turn of the loop.
  public func redraw() { due = true }

  func nextEvent(deadline: Int64) -> RadharcIPC.WindowEvent? {
    do { return try client?.nextEvent(deadline: deadline) } catch { return nil }
  }

  /// Radharc's events: configures, credits, moves and close requests.
  func pumpChannel(deadline: Int64) {
    while let e = nextEvent(deadline: deadline) {
      switch e {
      case .scaling(let s): scaled(s)
      case .configure(let c): configured(c)
      case .frame(let f):
        credits = Int(f.credits)
        presents += 1
        if undrawn && credits > 0 { due = true }
      case .moved(let x, let y): onMoved?(x, y)
      case .closeRequested: onCloseRequested?()
      default: break
      }
    }
  }

  /// A scaling: the one for the configure in force is taken now (Radharc tells it once, when the window accepts scaling), one for a
  /// configure to come when that comes.
  func scaled(_ s: RadharcIPC.Scaling) {
    if s.seq == seq {
      setScale(Int(s.scale), logical: (Int(s.width), Int(s.height)))
    } else {
      scalings.append(s)
    }
  }

  /// Lays the app out at `logical` and draws it at scale `s` (120ths).
  func setScale(_ s: Int, logical: (width: Int, height: Int)) {
    guard s > 0, logical.width > 0, logical.height > 0 else { return }
    if s != scale || logical.width != Int(runner.ui.width) || logical.height != Int(runner.ui.height) {
      scale = s
      runner.ui.painter.scale = UIScale.factor(s)
      runner.ui.width = Float(logical.width)
      runner.ui.height = Float(logical.height)
      due = true
    }
  }

  /// Logical pixels per device pixel, to take the input ring's pointer (device pixels) to the app's.
  var factor: Float { UIScale.factor(scale) }

  /// A configure: the focus (a window that loses it closes its menus), its scale and logical size (the scaling before it, or the
  /// configure's own pixels at 120 when Radharc sends none), and a new size, which gets images of that size.
  func configured(_ c: RadharcIPC.Configure) {
    if focused && !c.focused { deactivated = true; due = true }
    seq = c.seq
    focused = c.focused
    var logical = (width: Int(c.width), height: Int(c.height))
    var s = 120
    if let k = scalings.last(where: { $0.seq == c.seq }) {
      logical = (Int(k.width), Int(k.height))
      s = Int(k.scale)
    } else if scale != 120 {
      // (A configure with no scaling of its own: the size in force at the scale in force.)
      s = scale
      logical = (UIScale.logical(Int(c.width), scale), UIScale.logical(Int(c.height), scale))
    }
    scalings.removeAll { $0.seq <= c.seq }
    setScale(s, logical: logical)
    let wanted = (width: Int(c.width), height: Int(c.height))
    guard wanted.width > 0, wanted.height > 0, wanted != size, var channel = client.take() else { return }
    var made: [Image] = []
    for _ in 0..<2 {
      guard let image = KitWindow.makeImage(&channel, id: nextImage, width: wanted.width, height: wanted.height) else { break }
      nextImage += 1
      made.append(image)
    }
    if made.count == 2 {
      for old in images { try? channel.removeImage(id: old.id) }
      images = made
      next = 0
      size = wanted
      reallocations += 1
      due = true
    } else {
      for image in made { try? channel.removeImage(id: image.id) }
    }
    client = consume channel
  }

  /// The input ring, gathered into what the next frame is given.
  func pumpInput(theme: Theme) {
    while let e = consumer?.pop() { take(e, dx: 0, dy: 0, theme: theme) }
    for p in popups {
      while let e = p.consumer?.pop() {
        if e.kind == .wheel { popupWheels += 1 }
        if e.kind == .buttonDown && e.code == 2 { popupSecondaries += 1 }
        take(e, dx: Float(p.area.x), dy: Float(p.area.y), theme: theme)
      }
    }
  }

  /// One input event, its pointer moved by (`dx`, `dy`) device pixels (a popup's is in its own corner's), then taken to logical ones.
  func take(_ e: InputEvent, dx: Float, dy: Float, theme: Theme) {
    events += 1
    shift = e.modifiers & InputEvent.Modifier.shift != 0
    control = e.modifiers & InputEvent.Modifier.control != 0
    let alt = e.modifiers & InputEvent.Modifier.alt != 0
    switch e.kind {
    case .pointerAbsolute, .pointerMotion:
      pointer = ((Float(e.x) + dx) / factor, (Float(e.y) + dy) / factor)
      moved = true
      due = true
    case .buttonDown:
      // A press is judged against what the last frame found under the pointer: a frame comes first if the pointer moved since.
      if moved && e.code != 2 { frame(theme: theme) }
      if e.code == 2 { secondary = true } else { pressed = true; down = true }
      due = true
    case .buttonUp:
      if e.code != 2 {
        if pressed { frame(theme: theme) }
        released = true
        down = false
      }
      due = true
    case .wheel: scroll += Float(e.y) * -40; due = true
    case .keyDown:
      if let k = Session.key(e) {
        keys.append(KeyPress(k, shift: shift, control: control, alt: alt))
        if case .character(let ch) = k, !control, let u = Unicode.Scalar(ch) { text.unicodeScalars.append(u) }
        due = true
      }
    case .lost: down = false
    default: break
    }
  }

  /// Builds a frame from what has come, and draws and presents it when it changed.
  func frame(theme: Theme) {
    var input = FrameInput(pointerX: pointer.x, pointerY: pointer.y, down: down, pressed: pressed, released: released,
                           scroll: scroll, keys: keys, text: text, secondaryPressed: secondary)
    input.shift = shift
    input.control = control
    input.deactivated = deactivated
    input.time = Clock.monotonic()
    pressed = false; released = false; secondary = false; deactivated = false; moved = false; scroll = 0; keys = []; text = ""
    let changed = runner.frame(input)
    frames += 1
    due = false
    // A frame that changed is drawn when a credit allows: built without one, it is owed, and drawn when the credit comes back (the
    // frames built meanwhile compare with it, not with what was presented, so they may find nothing changed).
    if changed { undrawn = true }
    if (undrawn || images[next].drawn == 0) && credits > 0 { draw(theme: theme) }
  }

  func draw(theme: Theme) {
    let image = images[next]
    var view = unsafe PixelView(image.mapping.address.assumingMemoryBound(to: UInt32.self), stride: size.width, width: size.width, height: size.height)
    view.fill(x0: 0, y0: 0, x1: size.width, y1: size.height, theme.color("chrome") & 0xFF_FFFF)
    runner.ui.painter.render(into: &view, region: (0, 0, size.width, size.height))
    image.drawn += 1
    try? image.fence.add(1)
    number += 1
    credits -= 1
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(size.width), height: Int32(size.height))
    do {
      try client?.present(seq: seq, width: UInt32(size.width), height: UInt32(size.height),
                          layers: [RadharcIPC.Layer(image: image.id, color: 0, area: all)], damage: [], acquire: image.drawn, number: number)
      next = 1 - next
      undrawn = false
    } catch {
      credits = 0
    }
  }
}

public final class Session {
  public var appName = ""
  public private(set) var theme: Theme
  public private(set) var fonts: Fonts
  public private(set) var windows: [KitWindow] = []
  /// Called after each frame is built (the app's status, a test's checks); true ends the session.
  public var afterFrame: (() -> Bool)? = nil
  /// Run on the loop after work handed to `waker` is seen, before the frames it asks for.
  public var onWake: (() -> Void)?
  /// Run before each window's frame.
  public var beforeFrame: ((KitWindow) -> Void)?
  /// The first window's size, for the programs that have only one.
  public var size: (width: Int, height: Int) { windows.first?.size ?? (0, 0) }
  /// The session ends when its last window closes, unless this is set.
  public var stayOpen = false
  var stopped = false
  let wakeBox = WakeBox()
  var fontsLoaded = false
  /// How long the loop waits for each window's channel, nanoseconds.
  public var poll: Int64 = 5_000_000

  /// What another thread rings to have the loop build a frame.
  public final class WakeBox: @unchecked Sendable {
    var pending = false
    let work = Locked<[() -> Void]>([])
  }

  public init(theme: Theme? = nil) throws {
    let t = theme ?? .base
    self.theme = t
    self.fonts = Fonts()
  }

  /// The faces in /bootfs/lib/fonts (a directory a family, a file a face).
  static func installedFonts(_ ns: Namespace) -> [Font] {
    var out: [Font] = []
    guard let families = try? ns.list("/bootfs/lib/fonts") else { return out }
    for family in families {
      let dir = "/bootfs/lib/fonts/" + family.name
      for face in (try? ns.list(dir)) ?? [] {
        guard var file = try? ns.open(dir + "/" + face.name) else { continue }
        var bytes: [UInt8] = []
        var offset: UInt64 = 0
        while let chunk = try? file.read(offset: offset, max: 65536), !chunk.isEmpty { bytes += chunk; offset += UInt64(chunk.count) }
        if let font = try? Font(bytes) { out.append(font) }
      }
    }
    return out
  }

  /// What wakes the loop from any thread.
  public var waker: @Sendable () -> Void {
    let box = wakeBox
    return { box.pending = true }
  }

  public func stop() { stopped = true }

  /// Runs `work` on the loop's thread before its next frame, from any thread (an app's model belongs to that thread), and wakes the loop.
  public func deliver(_ work: @escaping () -> Void) {
    wakeBox.work.withLock { $0.append(work) }
    wakeBox.pending = true
  }

  /// The faces the theme names, read once (a window's opening does it if nothing has).
  public func loadFonts(_ ns: Namespace) {
    if fontsLoaded { return }
    fontsLoaded = true
    fonts = Fonts(theme: theme, from: Session.installedFonts(ns))
  }

  /// Opens `app` in a window `width` by `height`: placed at `place` if given, as the desktop or a panel if asked.
  @discardableResult
  public func open(_ ns: Namespace, _ app: any App, width: Int32, height: Int32, at place: (x: Int32, y: Int32)? = nil,
                   desktop: Bool = false, panel: Bool = false) throws -> KitWindow {
    guard let cap = try? ns.connect("/svc/windows/compositor"), let session = try? IPCSession.attach(to: cap) else { throw SessionError.noCompositor }
    var compositor = RadharcIPC.CompositorClient(session: session)
    guard let opened = try? compositor.open(title: app.title, width: UInt32(width), height: UInt32(height)) else { throw SessionError.noWindow }
    var wcap: Handle?, input: Handle?, bell: Handle?
    let first = opened.take(window: &wcap, input: &input, doorbell: &bell)
    guard let wc = wcap, let wsession = try? IPCSession.attach(to: wc), let inputMemory = input else { throw SessionError.noWindow }
    var client = RadharcIPC.WindowClient(session: wsession)
    loadFonts(ns)
    guard let mapping = try? Mapping(inputMemory, length: UInt64(WindowInput.memoryBytes)),
      let c = unsafe InputConsumer(attaching: unsafe mapping.address, size: WindowInput.size)
    else { throw SessionError.noMemory }
    let size = (width: Int(first.width), height: Int(first.height))
    var images: [KitWindow.Image] = []
    for id in 1...2 {
      guard let image = KitWindow.makeImage(&client, id: UInt32(id), width: size.width, height: size.height) else { throw SessionError.noMemory }
      images.append(image)
    }
    // Drawn at the output's UI scale: a `scaling` before each configure, and one now for the first.
    try? client.acceptScaling()
    if !appName.isEmpty { try? client.setApp(appName) }
    if panel { try? client.setPanel(true) }
    if desktop { try? client.setRole(.desktop) }
    if let place { try? client.place(x: place.x, y: place.y) }
    let painter = Painter(theme: theme, fonts: fonts)
    let runner = Runner(app: app, painter: painter, width: Float(size.width), height: Float(size.height))
    runner.wake = { [wakeBox] in wakeBox.pending = true }
    let w = KitWindow(app: app, runner: runner, size: size)
    w.client = consume client
    w.consumer = consume c
    w.inputMapping = consume mapping
    w.images = images
    w.seq = first.seq
    w.markFocused(first.focused)
    windows.append(w)
    return w
  }

  /// Closes a window (its image and channel go with it); the session ends with its last, unless `stayOpen`.
  public func close(_ w: KitWindow) {
    w.closed = true
    w.popups.removeAll()
    windows.removeAll { $0 === w }
    w.client = nil
    if windows.isEmpty && !stayOpen { stopped = true }
  }

  // MARK: Popups

  /// A popup's events: its configure (a new size gets images of it) and its credit back, then what it shows.
  func pumpPopup(_ w: KitWindow, _ p: KitWindow.Popup) {
    var changed = false
    while let e = try? p.client?.nextEvent(deadline: 1) {
      switch e {
      case .configure(let c):
        p.seq = c.seq
        let wanted = (width: Int(c.width), height: Int(c.height))
        if wanted.width > 0, wanted.height > 0, wanted != p.size { reallocate(p, wanted) }
        p.stale = true
        changed = true
      case .frame(let f):
        p.credits = Int(f.credits)
        changed = true
      default: break
      }
    }
    if changed { present(p, of: w) }
  }

  /// Images of `size` for `p`, in place of its own.
  func reallocate(_ p: KitWindow.Popup, _ size: (width: Int, height: Int)) {
    guard var channel = p.client.take() else { return }
    var made: [KitWindow.Image] = []
    for _ in 0..<2 {
      guard let image = KitWindow.makeImage(&channel, id: p.nextImage, width: size.width, height: size.height) else { break }
      p.nextImage += 1
      made.append(image)
    }
    if made.count == 2 {
      for old in p.images { try? channel.removeImage(id: old.id) }
      p.images = made
      p.next = 0
      p.size = size
    } else {
      for image in made { try? channel.removeImage(id: image.id) }
    }
    p.client = consume channel
  }

  /// After a frame of `w`: a popup over each of its open menus' levels, at their place, or none. A level may reach past the window as
  /// far as its app allows (`overlayRoom`: a menu beside a panel); the areas are laid out in logical pixels and given to Radharc in the
  /// window's device pixels. The window draws its menus in its own images too, so a menu that can't have a popup is still seen inside it.
  func syncPopups(_ w: KitWindow) {
    guard !w.noPopups, !w.closed else { return }
    let room = w.runner.ui.overlayRoom
    let (width, height) = (w.runner.ui.width, w.runner.ui.height)
    let s = w.scale
    var areas: [(x: Int, y: Int, width: Int, height: Int)] = []
    for r in w.runner.ui.overlayAreas {
      let x0 = max(-Int(room.left), Int(r.x.rounded(.down))), y0 = max(-Int(room.top), Int(r.y.rounded(.down)))
      let x1 = min(Int(width + room.right), Int(r.x + r.width) + 1)
      let y1 = min(Int(height + room.bottom), Int(r.y + r.height) + 1)
      guard x1 > x0, y1 > y0 else { continue }
      let (dx0, dy0) = (UIScale.device(x0, s), UIScale.device(y0, s))
      areas.append((x: dx0, y: dy0, width: UIScale.device(x1, s) - dx0, height: UIScale.device(y1, s) - dy0))
    }
    // The levels no longer open go, last first.
    while w.popups.count > areas.count { w.popups.removeLast() }
    for (n, area) in areas.enumerated() {
      if n < w.popups.count {
        let p = w.popups[n]
        if p.area != area {
          try? p.client?.setPopupArea(x: Int32(area.x), y: Int32(area.y), width: UInt32(area.width), height: UInt32(area.height))
          p.area = area
        }
        p.stale = true
      } else if !openPopup(w, area) {
        w.noPopups = true
        w.popups.removeAll()
        return
      }
    }
    for p in w.popups { present(p, of: w) }
  }

  func openPopup(_ w: KitWindow, _ area: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
    guard let opened = try? w.client?.openPopup(title: w.app.title, x: Int32(area.x), y: Int32(area.y), width: UInt32(area.width),
                                                height: UInt32(area.height))
    else { return false }
    var pcap: Handle?, input: Handle?, bell: Handle?
    let first = opened.take(window: &pcap, input: &input, doorbell: &bell)
    guard let pc = pcap, let psession = try? IPCSession.attach(to: pc), let inputMemory = input else { return false }
    var client = RadharcIPC.WindowClient(session: psession)
    guard let mapping = try? Mapping(inputMemory, length: UInt64(WindowInput.memoryBytes)),
      let consumer = unsafe InputConsumer(attaching: unsafe mapping.address, size: WindowInput.size)
    else { return false }
    let size = (width: Int(first.width), height: Int(first.height))
    let p = KitWindow.Popup(area: area, size: size)
    for _ in 0..<2 {
      guard let image = KitWindow.makeImage(&client, id: p.nextImage, width: size.width, height: size.height) else { return false }
      p.nextImage += 1
      p.images.append(image)
    }
    p.seq = first.seq
    p.client = consume client
    p.consumer = consume consumer
    p.inputMapping = consume mapping
    w.popups.append(p)
    return true
  }

  /// A menu level's pixels in its popup: the window's last frame drawn again from the popup's corner, into the popup's own image. An
  /// area of a new size waits for its configure: Radharc shows the popup where it was until it presents for where it is.
  func present(_ p: KitWindow.Popup, of w: KitWindow) {
    guard p.stale, p.credits > 0, p.size.width == p.area.width, p.size.height == p.area.height, p.images.count == 2 else { return }
    let image = p.images[p.next]
    let (sx, sy, cols, rows) = (p.area.x, p.area.y, p.size.width, p.size.height)
    var view = unsafe PixelView(image.mapping.address.assumingMemoryBound(to: UInt32.self), stride: cols, x0: sx, y0: sy, width: sx + cols,
                                height: sy + rows)
    view.fill(x0: sx, y0: sy, x1: sx + cols, y1: sy + rows, theme.color("chrome") & 0xFF_FFFF)
    w.runner.ui.painter.render(into: &view, region: (sx, sy, sx + cols, sy + rows))
    image.drawn += 1
    try? image.fence.add(1)
    p.number += 1
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(cols), height: Int32(rows))
    do {
      try p.client?.present(seq: p.seq, width: UInt32(cols), height: UInt32(rows),
                            layers: [RadharcIPC.Layer(image: image.id, color: 0, area: all)], damage: [], acquire: image.drawn,
                            number: p.number)
      p.credits -= 1
      p.next = 1 - p.next
      p.stale = false
    } catch {
      p.credits = 0
    }
  }

  /// The loop: returns when stopped.
  public func run() {
    while !stopped {
      var any = false
      for w in windows {
        w.pumpChannel(deadline: Clock.monotonic() + poll)
        for p in w.popups { pumpPopup(w, p) }
        w.pumpInput(theme: theme)
      }
      if wakeBox.pending {
        wakeBox.pending = false
        for work in wakeBox.work.withLock({ q in defer { q = [] }; return q }) { work() }
        onWake?()
        for w in windows { w.due = true }
      }
      for w in windows where w.due || w.runner.wantsFrame {
        beforeFrame?(w)
        w.frame(theme: theme)
        syncPopups(w)
        any = true
        if let stop = afterFrame, stop() { stopped = true }
        if stopped { break }
      }
      _ = any
    }
  }

  /// UICore's key for an input event (nil for one it doesn't act on).
  static func key(_ e: InputEvent) -> Key? {
    switch e.code {
    case 79: return .right
    case 80: return .left
    case 81: return .down
    case 82: return .up
    case 74: return .home
    case 77: return .end
    case 75: return .pageUp
    case 78: return .pageDown
    case 42: return .backspace
    case 76: return .delete
    case 40, 88: return .enter
    case 43: return .tab
    case 41: return .escape
    case 44: return .space
    case 58...69: return .function(Int(e.code) - 58 + 1)
    default: return e.character >= 0x20 ? .character(e.character) : nil
    }
  }
}
