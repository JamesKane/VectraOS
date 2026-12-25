// SPDX-License-Identifier: BSD-3-Clause

// bin/console (M3j; V2 item 8): the system's log on the screen. It reads
// the kernel's log ring (`debuglog`: a ring of its records, mapped read
// only) from the oldest record kept, as an OVERWRITE reader, and draws its
// lines on the boot framebuffer (devmgr's, `/dev/framebuffer`), as text
// written to its `write` leaf is. Radharc takes the screen from it: it
// calls `handoff` with a channel to itself, and the console draws in a
// window of Radharc's titled "System log" from then on. If that window
// goes, Radharc with it, the console is on the framebuffer again until the
// next `handoff`.
//
// Its tree:
//   status   the grid, records shown, frames, and where it draws
//   screen   the grid's text, a line a row
//   write    text written here is shown (ink)
//   kprint   the log as text, read from its oldest line kept and then as
//            it comes (`log -f`; manifests mount it at /dev/kprint)
//   handoff  RadharcIPC.Handoff: the compositor takes the screen

import Console
import IPC
import Node
import Radharc
import Ring
import Sys

/// The kernel's log ring, as it makes it, and a record in it: a sequence
/// (8 bytes), its time (8, ns since the kernel started), a core (2), its
/// length (2, at 18) and from 24 up to 40 bytes of the text the kernel's
/// console was written. A record isn't a line: a line is as many as it takes.
enum LogRing {
  static let slotSize = 64
  static let slotCount = 512
  static let format: UInt64 = 0x4c4f_4701
  static let header = 24

  static func record(_ slot: [UInt8]) -> (time: UInt64, text: [UInt8]) {
    var time: UInt64 = 0
    for i in 0..<8 { time |= UInt64(slot[8 + i]) << (8 * UInt64(i)) }
    let length = min(Int(slot[18]) | Int(slot[19]) << 8, slotSize - header)
    return (time, Array(slot[header..<header + length]))
  }
}

/// The log as text for `kprint` (D79's `log -f`): its last `limit` bytes
/// of lines, each as the screen shows it, and where they start
/// in all the log has had, so each reader keeps its own place.
final class Kept: @unchecked Sendable {
  let lock = Lock()
  var bytes: [UInt8] = []
  /// The offset of `bytes[0]` in the whole log.
  var start: UInt64 = 0
  /// Told when lines come (the tree's `ready` for the stream).
  var added: (@Sendable () -> Void)?
  static let limit = 65536

  func append(_ line: [UInt8]) {
    let tell = lock.withLock { () -> (@Sendable () -> Void)? in
      bytes += line
      if bytes.count > Self.limit {
        let cut = bytes.count - Self.limit
        bytes.removeFirst(cut)
        start += UInt64(cut)
      }
      return added
    }
    tell?()
  }

  /// A reader from the oldest line kept: up to `max` bytes from its place
  /// (moved up to what is kept, if the log has passed it), nil when it
  /// has read everything so far (its read waits).
  func reader() -> NodeStreamChannel {
    var at = lock.withLock { start }
    return NodeStreamChannel(take: { [self] max in
      lock.withLock { () -> [UInt8]? in
        if at < start { at = start }
        let end = start + UInt64(bytes.count)
        guard at < end else { return nil }
        let from = Int(at - start), n = Swift.min(max, Int(end - at))
        at += UInt64(n)
        return Array(bytes[from..<(from + n)])
      }
    })
  }
}

/// The grid, shared by the log's thread and the tree's.
final class Shared: @unchecked Sendable {
  let lock = Lock()
  var grid: TextGrid
  /// What draws the grid: on the framebuffer, or in the window's image; nil while neither is there.
  var renderer: Renderer?
  /// How often a compositor has taken the screen, and whether the last one has it still.
  var takes = 0
  var taken = false
  /// The window the last one gave, until the log's thread has it.
  var opened: (window: ConsoleWindow, font: Font)?
  /// Rung by `handoff`.
  let bell: Counter
  /// Where it draws, for `status`.
  var place = "nowhere"
  /// Pixel rows drawn and not yet presented, all of them at first.
  var owed: (first: Int, last: Int)?
  var records = 0
  var dropped: UInt64 = 0
  var frames = 0
  var presents: Int64 = 0
  /// Whether the log's next byte starts a line (it gets its time).
  var atLineStart = true

  init(bell: consuming Counter) {
    self.bell = bell
    grid = TextGrid(columns: 100, rows: 30)
  }

  /// Draws with `next` from now on, the text shown so far carried over. Under the lock.
  func draw(on next: Renderer, _ place: String) {
    let fits = next.grid()
    grid = TextGrid(columns: fits.columns, rows: fits.rows, from: grid)
    renderer = next
    owed = (0, next.height)
    self.place = place
    draw()
  }

  /// A record's text shown, a line's first with its time before it; what
  /// was shown, for `kprint`. Under the lock.
  func show(time: UInt64, _ text: [UInt8]) -> [UInt8] {
    var shown: [UInt8] = []
    for b in text {
      if atLineStart {
        let ms = time / 1_000_000
        shown.append(UInt8(ascii: "["))
        Self.digits(ms / 1000, 5, into: &shown)
        shown.append(UInt8(ascii: "."))
        Self.digits(ms % 1000, 3, into: &shown)
        shown.append(UInt8(ascii: "]"))
        shown.append(UInt8(ascii: " "))
      }
      shown.append(b)
      atLineStart = b == 0x0A
    }
    grid.color = 0
    grid.write(shown)
    return shown
  }

  static func digits(_ v: UInt64, _ width: Int, into out: inout [UInt8]) {
    let s = Array(String(v).utf8)
    for _ in 0..<max(0, width - s.count) { out.append(UInt8(ascii: "0")) }
    out += s
  }

  /// Under the lock.
  func draw() {
    guard let renderer else { return }
    let dirty = grid.dirty
    renderer.render(&grid)
    frames += 1
    guard let first = dirty.firstIndex(of: true), let last = dirty.lastIndex(of: true) else { return }
    let rows = (first: first * renderer.font.height, last: (last + 1) * renderer.font.height)
    owed = owed.map { (first: min($0.first, rows.first), last: max($0.last, rows.last)) } ?? rows
  }
}

/// The console's window: one image the renderer draws into, presented
/// with the rows that changed. A present takes the window's one credit;
/// rows that change before its `frame` gives it back are presented then.
/// The log's thread has it. The image is drawn while it's shown: text can
/// tear for a frame, which a console can afford.
final class ConsoleWindow {
  var client: RadharcIPC.WindowClient
  /// Kept while the console runs: its end tells Radharc that the console has ended.
  let compositor: RadharcIPC.CompositorClient
  let mapping: Mapping
  let fence: Counter
  let width: Int
  let height: Int
  var seq: UInt64
  var number: Int64 = 0
  var credits = 1
  /// Which of the takes of the screen gave it.
  var take = 0

  init(client: consuming RadharcIPC.WindowClient, compositor: consuming RadharcIPC.CompositorClient, mapping: consuming Mapping, fence: consuming Counter, width: Int, height: Int, seq: UInt64) {
    self.client = client
    self.compositor = compositor
    self.mapping = mapping
    self.fence = fence
    self.width = width
    self.height = height
    self.seq = seq
  }

  var pixels: UnsafeMutableRawPointer { unsafe mapping.address }

  /// Opens the window: the lower part of the screen less a margin, in whole
  /// cells, clear of where programs' first windows open.
  static func open(_ channel: consuming Handle) -> (window: ConsoleWindow, font: Font)? {
    var compositor = RadharcIPC.CompositorClient(channel: channel)
    let screen: RadharcIPC.ScreenInfo
    do { screen = try compositor.screen() } catch {
      print("console: the compositor didn't say its screen's size")
      return nil
    }
    let font = screen.width >= 2560 ? Font.spleen16x32 : Font.spleen8x16
    let top = Int(screen.height) * 11 / 20
    let columns = min(100, (Int(screen.width) - 64) / font.width)
    let rows = min(30, (Int(screen.height) - top - 24) / font.height)
    guard columns > 0, rows > 0 else {
      print("console: a screen of \(screen.width)x\(screen.height) is too small")
      return nil
    }
    let width = columns * font.width, height = rows * font.height
    // A window is asked for in logical pixels, which are more than one device pixel on an output at more than 100%.
    // The console draws a grid of cells in device pixels and doesn't ask to hear the scale, so it is opened again
    // for the logical size that is as many pixels as its grid.
    var channel: Handle?, input: Handle?, doorbell: Handle?
    var (logical, lines) = (width, height)
    var first = RadharcIPC.Configure(seq: 0, width: 0, height: 0, focused: false)
    for _ in 0..<2 {
      guard let opened = try? compositor.open(title: "System log", width: UInt32(logical), height: UInt32(lines)) else {
        print("console: the compositor refused a window")
        return nil
      }
      first = opened.take(window: &channel, input: &input, doorbell: &doorbell)
      let made = Int(first.width)
      if made == width || made <= 0 { break }
      (logical, lines) = ((width * width + made / 2) / made, (height * width + made / 2) / made)
    }
    guard let channel = channel.take() else { return nil }
    var client = RadharcIPC.WindowClient(channel: channel)
    do {
      let bytes = UInt64(width * height * 4)
      let memory = try Memory.create(pages: (bytes + 4095) / 4096)
      let mapping = try Mapping(memory, length: bytes)
      let fence = try Counter.create()
      var fenceMemory: Handle?, fenceSignal: Handle?
      try fence.duplicate().take(memory: &fenceMemory, signal: &fenceSignal)
      guard let fenceMemory = fenceMemory.take(), let fenceSignal = fenceSignal.take() else { return nil }
      try client.addImage(id: 1, vmo: try memory.duplicate(Rights.mapRead | Rights.grant), width: UInt32(width), height: UInt32(height),
                          stride: UInt32(width), fence: fenceMemory, signal: fenceSignal)
      try? client.place(x: Int32(max(0, (Int(screen.width) - width) / 2)), y: Int32(top))
      return (ConsoleWindow(client: client, compositor: compositor, mapping: mapping, fence: fence, width: width, height: height, seq: first.seq), font)
    } catch {
      print("console: can't make its window's image")
      return nil
    }
  }

  /// Takes the events that come before `deadline` (a configure's sequence:
  /// the console keeps its size; a frame's credit). False once the window
  /// is gone, Radharc with it.
  func events(until deadline: Int64) -> Bool {
    while true {
      do {
        switch try client.nextEvent(deadline: deadline) {
        case .configure(let c): seq = c.seq
        case .frame(let f): credits = Int(f.credits)
        case .moved, .viewGone, .scaling: break  // it doesn't place itself again, nor embed, nor ask for its scale
        case .dragOver, .dragLeft, .drop, .dragEnded: break  // nor drag
        case .chosen: break  // nor choose
        case .closeRequested: break  // the system log stays (M6l)
        }
      } catch {
        if case .transport(let status) = error, status == .timedOut { return true }
        return false
      }
      if Clock.monotonic() >= deadline { return true }
    }
  }

  /// Presents what `shared` has drawn, if there's a credit.
  func present(_ shared: Shared) {
    guard credits > 0, let rows = shared.lock.withLock({ () -> (first: Int, last: Int)? in
      defer { shared.owed = nil }
      return shared.owed
    }) else { return }
    credits -= 1
    number += 1
    try? fence.add(1)
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(width), height: Int32(height))
    let damage = RadharcIPC.Area(x: 0, y: Int32(rows.first), width: Int32(width), height: Int32(rows.last - rows.first))
    do {
      try client.present(seq: seq, width: UInt32(width), height: UInt32(height), layers: [RadharcIPC.Layer(image: 1, color: 0, area: all)],
                         damage: [damage], acquire: number, number: number)
    } catch {
      // No credit after all: kept for the next frame.
      shared.lock.withLock {
        shared.owed = shared.owed.map { (first: min($0.first, rows.first), last: max($0.last, rows.last)) } ?? rows
      }
      credits = 0
    }
    shared.lock.withLock { shared.presents = number }
  }
}

/// The boot framebuffer, mapped for as long as the console runs.
final class Screen: @unchecked Sendable {
  let pages: NodeIPC.Memory
  let info: Framebuffer
  let at: UInt64

  /// Devmgr's (devmgr(8)), nil where the firmware left none.
  init?(_ ns: Namespace) {
    guard let text = ns.readText("/dev/framebuffer/info"), let info = Framebuffer(described: text),
      let pages = try? ns.memory("/dev/framebuffer/window", executable: false), let at = try? Framebuffer.map(info, pages.vmo)
    else { return nil }
    self.info = info
    self.pages = pages
    self.at = at
  }

  func renderer() -> Renderer {
    unsafe Renderer(unsafe: UnsafeMutableRawPointer(bitPattern: UInt(at))!, width: Int(info.width), height: Int(info.height),
                    stride: Int(info.stride), format: info.bgr ? .rgbx888 : .bgr888x,
                    font: info.width >= 2560 ? Font.spleen16x32 : Font.spleen8x16)
  }
}

/// The log's thread: the ring's records drawn as they come, and the
/// window's events. Nothing wakes a reader of the kernel's log, so it
/// looks ten times a second.
final class Follower: @unchecked Sendable {
  let log: Mapping
  let size: Int
  let shared: Shared
  let kept: Kept
  let screen: Screen?
  var window: ConsoleWindow?

  init(log: consuming Mapping, size: Int, shared: Shared, kept: Kept, screen: Screen?) {
    self.log = log
    self.size = size
    self.shared = shared
    self.kept = kept
    self.screen = screen
  }

  /// On the framebuffer, unless a compositor has it.
  func toScreen() {
    guard let screen else { return }
    let renderer = screen.renderer()
    let grid = shared.lock.withLock { () -> (columns: Int, rows: Int)? in
      guard !shared.taken else { return nil }
      shared.draw(on: renderer, "framebuffer")
      return (shared.grid.columns, shared.grid.rows)
    }
    guard let grid else { return }
    print("console: the system log on the screen, \(renderer.width)x\(renderer.height), \(grid.columns)x\(grid.rows) cells of Spleen "
      + "\(renderer.font.width)x\(renderer.font.height), at \(Clock.monotonic() / 1_000_000) ms")
  }

  /// In a window of the compositor that took the screen.
  func toWindow(_ opened: ConsoleWindow, _ font: Font) {
    let renderer = unsafe Renderer(unsafe: opened.pixels, width: opened.width, height: opened.height, stride: opened.width,
                                   format: .rgbx888, font: font)
    let grid = shared.lock.withLock { () -> (columns: Int, rows: Int) in
      shared.draw(on: renderer, "window")
      return (shared.grid.columns, shared.grid.rows)
    }
    window = opened
    print("console: the system log in a window, \(opened.width)x\(opened.height), \(grid.columns)x\(grid.rows) cells of Spleen "
      + "\(font.width)x\(font.height)")
  }

  func run() -> Never {
    guard var ring = unsafe NativeRing(attaching: log.address, size: size, producer: false, slotSize: LogRing.slotSize,
                                       format: LogRing.format, flags: RingLayout.overwrite)
    else { Process.fail("the kernel's log isn't a ring of its kind") }
    var slot = [UInt8](repeating: 0, count: LogRing.slotSize)
    toScreen()
    while true {
      let rung = shared.bell.read()
      if let (opened, font) = shared.lock.withLock({ () -> (window: ConsoleWindow, font: Font)? in
        defer { shared.opened = nil }
        return shared.opened
      }) {
        toWindow(opened, font)
      }
      var dropped: UInt64 = 0
      var records = 0
      var lines: [UInt8] = []
      shared.lock.withLock {
        while unsafe slot.withUnsafeMutableBytes({ unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }) {
          let record = LogRing.record(slot)
          lines += shared.show(time: record.time, record.text)
          records += 1
        }
        shared.records += records
        shared.dropped += dropped
        if records > 0 { shared.draw() }
      }
      if !lines.isEmpty { kept.append(lines) }
      let until = Clock.monotonic() + 100_000_000
      guard let window else {
        // (A take that came to nothing, its compositor gone before it gave a window, leaves the screen free.)
        if screen != nil, shared.lock.withLock({ !shared.taken && shared.renderer == nil }) { toScreen() }
        _ = try? shared.bell.wait(until: rung + 1, deadline: until)
        continue
      }
      window.present(shared)
      if !window.events(until: until) {
        // Radharc has gone, and its hold of the screen with it, unless the next one has taken it already.
        self.window = nil
        shared.lock.withLock {
          if window.take == shared.takes { shared.taken = false }
          shared.renderer = nil
          shared.place = "nowhere"
        }
        toScreen()
      }
    }
  }
}

/// The compositor's call that takes the screen. Nothing is drawn on the
/// framebuffer once it has its reply. The window is opened on a thread of
/// its own: the compositor waits for that reply, and may not serve for as
/// long as a locked volume holds it up, while the log is still followed.
struct Handoff: RadharcIPC.HandoffHandler {
  let shared: Shared
  func take(compositor: consuming Handle) {
    let raw = compositor.release()
    let take = shared.lock.withLock { () -> Int in
      shared.renderer = nil
      shared.place = "nowhere"
      shared.taken = true
      shared.opened = nil
      shared.takes += 1
      return shared.takes
    }
    let shared = shared
    let opener = try? Thread.spawn {
      let opened = ConsoleWindow.open(Handle(raw: raw))
      opened?.window.take = take
      shared.lock.withLock {
        guard take == shared.takes else { return }
        if let opened { shared.opened = opened } else { shared.taken = false }
      }
      try? shared.bell.add(1)
    }
    if opener == nil { print("console: no thread to open its window on") }
  }
}

@main struct ConsoleProgram {
  static func main() {
    let start = Startup.current
    guard let ns = Namespace.process else { Process.fail("no namespace") }
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    guard let log = start.take(HandleType.log) else { Process.fail("no log (its manifest's `debuglog`)") }
    let ringSize = RingLayout.size(slotSize: LogRing.slotSize, count: LogRing.slotCount)!
    guard let mapping = try? Mapping(log, length: UInt64(ringSize), writable: false) else { Process.fail("can't map the log") }
    guard let bell = try? Counter.create() else { Process.fail("no counter") }
    let screen = Screen(ns)
    if screen == nil { print("console: no boot framebuffer: the log is shown once a compositor gives it a window") }
    let shared = Shared(bell: bell)
    let kept = Kept()

    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: {
      shared.lock.withLock {
        var text = "grid \(shared.grid.columns)x\(shared.grid.rows)\n"
        if let r = shared.renderer { text += "font spleen \(r.font.width)x\(r.font.height)\n" }
        text += "records \(shared.records) dropped \(shared.dropped)\nframes \(shared.frames) presents \(shared.presents)\n"
        text += shared.place
        if let r = shared.renderer { text += " \(r.width)x\(r.height)" }
        return text + "\n"
      }
    })
    tree.text("screen", read: {
      var text = ""
      shared.lock.withLock { for r in 0..<shared.grid.rows { text += shared.grid.text(r) + "\n" } }
      return text
    })
    // kprint: the log as text, from the oldest line kept, each reader
    // waiting for more once it has read all there is (D84).
    let kprint = tree.stream("kprint", NodeStream(perChannel: { kept.reader() }))
    kept.lock.withLock { kept.added = { tree.ready(kprint) } }
    tree.text("write", read: { "" }, write: { (text: String) throws(NodeError) in
      shared.lock.withLock {
        shared.grid.color = 1
        shared.grid.write(Array(text.utf8))
        shared.draw()
      }
    })
    tree.service("handoff") { (channel: consuming Handle) throws(Status) in
      try dispatcher.add(RadharcIPC.HandoffServer(channel: channel, impl: Handoff(shared: shared)))
    }
    do throws(Status) {
      let follower = Follower(log: mapping, size: ringSize, shared: shared, kept: kept, screen: screen)
      _ = try Thread.spawn { follower.run() }.release()
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
