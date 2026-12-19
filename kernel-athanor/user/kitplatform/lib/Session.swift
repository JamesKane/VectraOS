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

  var client: RadharcIPC.WindowClient?
  var consumer: InputConsumer?
  var inputMapping: Mapping?
  var images: [Image] = []
  var next = 0
  var seq: UInt64 = 0
  var number: Int64 = 0
  var credits = 1
  var due = true
  var closed = false
  // What the input ring has said since the last frame.
  var pointer = (x: Float(-1), y: Float(-1))
  var down = false, shift = false, control = false
  var pressed = false, released = false, secondary = false
  var scroll: Float = 0
  var keys: [KeyPress] = []
  var text = ""

  final class Image {
    let mapping: Mapping
    let fence: Counter
    var drawn: Int64 = 0
    init(mapping: consuming Mapping, fence: consuming Counter) { self.mapping = mapping; self.fence = fence }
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
      case .configure(let c): seq = c.seq; focused = c.focused
      case .frame(let f): credits = Int(f.credits); presents += 1
      case .moved(let x, let y): onMoved?(x, y)
      case .closeRequested: onCloseRequested?()
      default: break
      }
    }
  }

  /// The input ring, gathered into what the next frame is given.
  func pumpInput() {
    while let e = consumer?.pop() {
      events += 1
      shift = e.modifiers & InputEvent.Modifier.shift != 0
      control = e.modifiers & InputEvent.Modifier.control != 0
      let alt = e.modifiers & InputEvent.Modifier.alt != 0
      switch e.kind {
      case .pointerAbsolute, .pointerMotion: pointer = (Float(e.x), Float(e.y)); due = true
      case .buttonDown:
        if e.code == 2 { secondary = true } else { pressed = true; down = true }
        due = true
      case .buttonUp:
        if e.code != 2 { released = true; down = false }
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
  }

  /// Builds a frame from what has come, and draws and presents it when it changed.
  func frame(theme: Theme) {
    var input = FrameInput(pointerX: pointer.x, pointerY: pointer.y, down: down, pressed: pressed, released: released,
                           scroll: scroll, keys: keys, text: text, secondaryPressed: secondary)
    input.shift = shift
    input.control = control
    input.time = Clock.monotonic()
    pressed = false; released = false; secondary = false; scroll = 0; keys = []; text = ""
    let changed = runner.frame(input)
    frames += 1
    due = false
    if (changed || images[next].drawn == 0) && credits > 0 { draw(theme: theme) } else if changed { due = true }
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
                          layers: [RadharcIPC.Layer(image: UInt32(next + 1), color: 0, area: all)], damage: [], acquire: image.drawn, number: number)
      next = 1 - next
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
    let bytes = size.width * size.height * 4
    var images: [KitWindow.Image] = []
    for id in 1...2 {
      guard let memory = try? Memory.create(pages: UInt64((bytes + 4095) / 4096)), let map = try? Mapping(memory, length: UInt64(bytes)),
        let fence = try? Counter.create(), let theirs = try? fence.duplicate(), let shared = try? memory.copy(Rights.mapRead | Rights.grant)
      else { throw SessionError.noMemory }
      var fenceMemory: Handle?, fenceSignal: Handle?
      theirs.take(memory: &fenceMemory, signal: &fenceSignal)
      guard let fm = fenceMemory, let fs = fenceSignal,
        (try? client.addImage(id: UInt32(id), vmo: shared, width: UInt32(size.width), height: UInt32(size.height), stride: UInt32(size.width),
                              fence: fm, signal: fs)) != nil
      else { throw SessionError.noWindow }
      images.append(KitWindow.Image(mapping: map, fence: fence))
    }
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
    windows.append(w)
    return w
  }

  /// Closes a window (its image and channel go with it); the session ends with its last, unless `stayOpen`.
  public func close(_ w: KitWindow) {
    w.closed = true
    windows.removeAll { $0 === w }
    w.client = nil
    if windows.isEmpty && !stayOpen { stopped = true }
  }

  /// The loop: returns when stopped.
  public func run() {
    while !stopped {
      var any = false
      for w in windows {
        w.pumpChannel(deadline: Clock.monotonic() + poll)
        w.pumpInput()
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
