// [BM] What the compositor's state and its trees share: the trusted prompt's, the clipboard's, the lock's and the drags' channels, and the frame drawer.
import IPC
import Kbdfs
import Node
import OpenType
import Radharc
import Sys
import Themes
import UICore

/// What the chooser is told: to begin a question in `view`, or (no view) that one is over.
final class ChooserJob: @unchecked Sendable {
  let id: UInt64
  let begins: Bool
  var view: RadharcIPC.Opened?
  var mode = RadharcIPC.ChooseMode.open
  var types: [String] = []
  var name = "", app = ""
  init(id: UInt64) {
    self.id = id
    begins = false
    view = nil
  }
  init(id: UInt64, view: consuming RadharcIPC.Opened, mode: RadharcIPC.ChooseMode, types: [String], name: String, app: String) {
    self.id = id
    begins = true
    self.view = consume view
    self.mode = mode
    self.types = types
    self.name = name
    self.app = app
  }
}

/// One `choose` question on the trusted prompt: its window and its embedded
/// chooser view.
final class ChooserAsk: @unchecked Sendable {
  let id: UInt64
  let window: UInt32
  let view: UInt32
  var confirming = false
  init(id: UInt64, window: UInt32, view: UInt32) {
    self.id = id
    self.window = window
    self.view = view
  }
}

/// One open of `prompt`: the question it asked (0 until it writes one), and its answer once given.
final class PromptAsk: @unchecked Sendable {
  let tree: NodeTree
  var node: TreeNode?
  var id: UInt64 = 0
  var reply: [UInt8]?
  var read = false
  init(tree: NodeTree, node: TreeNode?) {
    self.tree = tree
    self.node = node
  }
}

/// One channel at `snarf` or a clipboard file: what it reads, taken from
/// the entry at its first read, and what it writes, collected until it
/// closes.
final class ClipChannel: @unchecked Sendable {
  var bytes: [UInt8]?
  var at = 0
  var writer: ClipWriter
  var refused = false
  init(snarf: Bool) { writer = ClipWriter(snarf: snarf) }
}

/// What a clipboard channel reads.
enum ClipSource {
  /// `snarf`'s text.
  case text
  /// A representation, by its name in `clip`.
  case named(String)
  case nothing
}

/// The clipboard's channel for `client`: reading `source` if it may
/// (D112), and writing an entry (`snarf`'s text or `clip/new`'s entry;
/// nil: not writable), committed when the channel closes.
func clipChannel(_ state: State, client: String, reads source: ClipSource, writes snarf: Bool?) -> NodeStreamChannel {
  let c = ClipChannel(snarf: snarf ?? false)
  let write: (([UInt8]) throws(NodeError) -> UInt32?)? =
    snarf == nil
    ? nil
    : { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
      guard !c.refused else { throw .invalid }
      do throws(ClipRefusal) { try c.writer.write(bytes) } catch {
        c.refused = true
        print("radharc: clip: \(client): \(error.reason)")
        throw .invalid
      }
      return UInt32(bytes.count)
    }
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    if case .nothing = source { return [] }
    return try state.lock.withLock { () throws(NodeError) -> [UInt8]? in
      state.clip.expire(now: Clock.monotonic())
      guard state.scene.mayRead(client: client) else {
        state.clipRefused += 1
        throw .denied
      }
      if c.bytes == nil {
        switch source {
        case .text: c.bytes = state.clip.text
        case .named(let name): c.bytes = state.clip.bytes(named: name) ?? []
        case .nothing: c.bytes = []
        }
      }
      let bytes = c.bytes ?? []
      let end = min(bytes.count, c.at + max)
      defer { c.at = end }
      return Array(bytes[c.at..<end])
    }
  }, write: write, closed: {
    guard c.writer.wrote, !c.refused else { return }
    let entry: ClipEntry
    do throws(ClipRefusal) { entry = try c.writer.finish() } catch {
      print("radharc: clip: \(client): \(error.reason)")
      return
    }
    let now = Clock.monotonic()
    let readers = state.lock.withLock { () -> [(NodeTree, TreeNode)] in
      state.clip.commit(entry, now: now)
      guard !entry.secret else { return [] }
      // Who wrote it (D117): its window's app, and the title of its
      // focused window, or its first.
      let own = state.scene.windows.filter { !$0.isView && same($0.owner, client) }
      let w = own.first { $0.id == state.scene.focused } ?? own.first
      let app = w.map { $0.app.isEmpty ? client : $0.app } ?? client
      state.clipFeed.add(entry, seq: state.clip.commits, source: app, origin: w?.title ?? "")
      return state.clipReaders
    }
    for (tree, node) in readers { state.later { tree.ready(node) } }
    // A secret entry is cleared after its life: by `tick` (each latch), and before any read or commit sees it.
  })
}

/// One channel at `lock` (D118): ready once it says so.
final class LockChannel: @unchecked Sendable {
  var ready = false
  var sent = ""
}

/// A `lock` channel: reads `locked` or `unlocked`, each read waiting for
/// a change; takes `ready [user=NAME]` and, once ready, `unlock`.
func lockChannel(_ state: State, client: String) -> NodeStreamChannel {
  let c = LockChannel()
  state.lock.withLock { state.lockChannels.append(c) }
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    state.lock.withLock { () -> [UInt8]? in
      let now = state.scene.locked ? "locked\n" : "unlocked\n"
      guard !same(now, c.sent) else { return nil }
      c.sent = now
      return Array(now.utf8.prefix(max))
    }
  }, write: { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
    let word = bytes.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A }).first.map { String(decoding: $0, as: UTF8.self) }
    let ok = state.lock.withLock { () -> Bool in
      if let word, same(word, "ready") {
        c.ready = true
        state.wake()  // the lock's deadline may be armed now
        return true
      }
      guard let word, same(word, "unlock"), c.ready else { return false }
      state.unlockScreen(now: Clock.monotonic())
      return true
    }
    guard ok else {
      print("radharc: lock: \(client): not a word it takes")
      throw .invalid
    }
    return UInt32(bytes.count)
  }, closed: {
    state.lock.withLock { state.lockChannels.removeAll { $0 === c } }
  })
}

/// A `clipboard` channel (D117): each entry committed after it opened
/// that isn't secret, whole, in order; a read waits for the next.
func clipFeedChannel(_ state: State) -> NodeStreamChannel {
  final class Reader: @unchecked Sendable {
    var seq = 0
    var bytes: [UInt8] = []
    var at = 0
  }
  let r = Reader()
  r.seq = state.lock.withLock { state.clip.commits }
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    if r.at == r.bytes.count {
      guard let next = state.lock.withLock({ state.clipFeed.next(after: r.seq) }) else { return nil }
      r.seq = next.seq
      r.bytes = next.bytes
      r.at = 0
    }
    let end = min(r.bytes.count, r.at + max)
    defer { r.at = end }
    return Array(r.bytes[r.at..<end])
  })
}

/// A drag's event for a window, queued for its server.
enum DragEvent {
  case over([String], Int32, Int32)
  case left
  case drop([String], Int32, Int32)
  case ended(Bool)

  /// Where the drag is now, which the next such says again.
  var hover: Bool {
    switch self {
    case .over, .left: true
    case .drop, .ended: false
    }
  }
}

extension WindowState {
  /// For a client that is behind, what is held for it: of each state, the latest. Under the lock. (`chosen` and
  /// `viewsGone` are bounded by what the window asked and embeds.)
  func keepLatest() {
    if pending.count > 1 { pending.removeFirst(pending.count - 1) }
    if let c = pending.last { scalings.removeAll { $0.seq != c.seq } }
    if frames.count > 1 { frames.removeFirst(frames.count - 1) }
    if moves.count > 1 { moves.removeFirst(moves.count - 1) }
    if let last = drags.lastIndex(where: { $0.hover }) {
      var kept: [DragEvent] = []
      for (n, d) in drags.enumerated() where n == last || !d.hover { kept.append(d) }
      drags = kept
    }
  }
}

/// A client's `drag`: an entry in `clip/new`'s form, which starts a drag
/// when the channel closes, if the left button is held on one of the
/// client's windows' content since it pressed there.
func dragChannel(_ state: State, client: String) -> NodeStreamChannel {
  let c = ClipChannel(snarf: false)
  return NodeStreamChannel(take: { _ in [] }, write: { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
    guard !c.refused else { throw .invalid }
    do throws(ClipRefusal) { try c.writer.write(bytes) } catch {
      c.refused = true
      print("radharc: drag: \(client): \(error.reason)")
      throw .invalid
    }
    return UInt32(bytes.count)
  }, closed: {
    guard c.writer.wrote, !c.refused, let entry = try? c.writer.finish() else { return }
    state.lock.withLock {
      let types = entry.representations.map { $0.type }
      for w in state.scene.windows where w.owner.utf8.elementsEqual(client.utf8) {
        guard let effects = state.scene.startDrag(source: w.id, types: types) else { continue }
        state.dragEntry = entry
        state.drags += 1
        state.apply(effects)
        state.noteChanges()
        state.wake()
        return
      }
      print("radharc: drag: \(client): no press held on its windows")
    }
  })
}

/// A representation dropped on one of `client`'s windows, by name, while
/// it may still be read.
func dropChannel(_ state: State, client: String, name: String) -> NodeStreamChannel {
  let c = ClipChannel(snarf: false)
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    try state.lock.withLock { () throws(NodeError) -> [UInt8]? in
      if c.bytes == nil {
        guard let d = state.dropped, let w = state.scene.window(d.window), w.owner.utf8.elementsEqual(client.utf8) else { throw .denied }
        c.bytes = d.entry.representations.first { $0.name.utf8.elementsEqual(name.utf8) }?.bytes ?? []
      }
      let bytes = c.bytes ?? []
      let end = min(bytes.count, c.at + max)
      defer { c.at = end }
      return Array(bytes[c.at..<end])
    }
  })
}

/// The clipboard's representations shown in a client's `clip`.
final class ClipShown: @unchecked Sendable {
  var names: [String] = []
}

func rect(_ a: RadharcIPC.Area) -> Radharc.Rect {
  Radharc.Rect(x: Int(a.x), y: Int(a.y), width: Int(a.width), height: Int(a.height))
}
/// Windows' frames drawn off the latch thread: a thread of its own with
/// the painter, which keeps its glyphs and their places together, taking
/// the windows' asks in turn. A new theme's painter drops what was asked.
final class FrameDrawer: @unchecked Sendable {
  /// A window's frame for a title and focus, or its clock's face for a
  /// time and an area's size (D114).
  enum Job {
    case frame(window: UInt32, title: String, focused: Bool, zoomable: Bool, scale: Int)
    case clock(window: UInt32, text: String, width: Int, height: Int, scale: Int)
  }
  let lock = Lock()
  var painter: Painter?
  var generation = 0
  var jobs: [Job] = []
  let bell: Counter
  var rung: Int64 = 0

  init?(_ state: State) {
    guard let c = try? Counter.create() else { return nil }
    bell = c
    _ = try? Thread.spawn { [self] in
      var seen: Int64 = 0
      while true {
        let next = lock.withLock { () -> (Int, Job, Painter)? in
          guard !jobs.isEmpty, let p = painter else { return nil }
          return (generation, jobs.removeFirst(), p)
        }
        guard let (g, job, p) = next else {
          _ = try? bell.wait(until: seen + 1)
          seen = bell.read()
          continue
        }
        var painter = p
        switch job {
        case .frame(let window, let title, let focused, let zoomable, let scale):
          let t = FrameTemplate(&painter, title: title, focused: focused, zoomable: zoomable, scale: scale)
          if keep(g, painter) { state.lock.withLock { state.drawn(t, window: window) } }
        case .clock(let window, let text, let width, let height, let scale):
          let f = ClockFace(&painter, text: text, width: width, height: height, scale: scale)
          if keep(g, painter) { state.lock.withLock { state.drawn(f, window: window) } }
        }
      }
    }.release()
  }

  /// Its glyphs kept for the next, unless the theme changed meanwhile:
  /// whether what was drawn is still wanted.
  func keep(_ g: Int, _ p: Painter) -> Bool {
    lock.withLock { () -> Bool in
      guard g == generation else { return false }
      painter = p
      return true
    }
  }

  /// The theme's painter from now on; what was asked before is dropped.
  func use(_ p: Painter) {
    lock.withLock {
      painter = p
      generation += 1
      jobs = []
    }
    ring()
  }

  func ask(window: UInt32, title: String, focused: Bool, zoomable: Bool, scale: Int) {
    lock.withLock { jobs.append(.frame(window: window, title: title, focused: focused, zoomable: zoomable, scale: scale)) }
    ring()
  }

  func ask(clock window: UInt32, text: String, width: Int, height: Int, scale: Int) {
    lock.withLock { jobs.append(.clock(window: window, text: text, width: width, height: height, scale: scale)) }
    ring()
  }

  func ring() {
    try? bell.add(1)
  }
}

/// The faces in /lib/fonts (a directory a family, a file a face).
func faces(_ ns: Namespace) -> [OpenType.Font] {
  guard let families = try? ns.list("/lib/fonts") else { return [] }
  var out: [OpenType.Font] = []
  for family in families {
    let dir = "/lib/fonts/" + family.name
    // (Bytes compared: tier 0 has no Unicode tables.)
    for face in (try? ns.list(dir)) ?? []
    where face.name.utf8.reversed().starts(with: ".ttf".utf8.reversed())
      || face.name.utf8.reversed().starts(with: ".otf".utf8.reversed()) {
      if var f = try? ns.open(dir + "/" + face.name), let bytes = try? f.readAll(), let font = try? OpenType.Font(bytes) {
        out.append(font)
      }
    }
  }
  return out
}


/// An input event, routed: the pointer moves the cursor and works the
/// scene; keys go to the focused window; the pointer's events go to the
/// window under it, in its content's coordinates. Under the lock.
func route(_ e: InputEvent, _ state: State) {
  let scene = state.scene
  // The mouse's absolute positions are in the boot framebuffer's pixels:
  // on a display's outputs (D120), the desk's.
  var e = e
  if e.kind == .pointerAbsolute, let from = state.pointerSpace, from.width > 0, from.height > 0 {
    e.x = Int32(Int(e.x) * scene.width / from.width)
    e.y = Int32(Int(e.y) * scene.height / from.height)
  }
  let now = Clock.monotonic()
  state.input(now)
  // The prompt or the lock comes up: every window is told it holds nothing, and hears no release of what it held.
  let taken = scene.prompts.showing != nil || scene.locked
  if taken && !state.inputTaken { for ws in state.windows { ws.takeAway() } }
  state.inputTaken = taken
  // Control-Alt-Delete (D118): Radharc's alone, always. Unlocked, it
  // locks; locked, it empties the unlock field.
  let both = InputEvent.Modifier.control | InputEvent.Modifier.alt
  if e.kind == .keyDown || e.kind == .keyUp, e.code == 0x4C, e.modifiers & both == both {
    state.keys += 1
    if e.kind == .keyDown, e.flags & InputEvent.isRepeat == 0 {
      state.attentions += 1
      if scene.locked { scene.clearUnlock(now: now) } else { _ = state.lockScreen(now: now) }
    }
    state.wake()
    return
  }
  // Locked with no question up: nothing hears anything.
  if scene.locked && scene.prompts.showing == nil {
    switch e.kind {
    case .keyDown, .keyUp:
      state.keys += 1
      state.desk.released(e)
    case .pointerMotion: _ = scene.moveBy(Int(e.ax), Int(e.ay))
    case .pointerAbsolute: _ = scene.moveTo(Int(e.x), Int(e.y))
    default: break
    }
    state.wake()
    return
  }
  // The prompt up: the pointer moves the cursor and works it, and no
  // window hears anything (except a chooser prompt's embedded view).
  if let q = scene.prompts.showing {
    let view = q.view != 0 ? state.window(q.view) : nil
    let chooser = scene.promptLayout?.chooser
    switch e.kind {
    case .keyDown, .keyUp:
      state.keys += 1
      state.desk.released(e)
      if e.code != 0x29, let view { view.deliver(e) }
    case .pointerMotion:
      state.pointer += 1
      _ = scene.moveBy(Int(e.ax), Int(e.ay))
      if let view, let c = chooser {
        var out = e
        out.kind = .pointerAbsolute
        out.x = Int32(scene.pointer.x - c.x)
        out.y = Int32(scene.pointer.y - c.y)
        view.deliver(out)
      }
    case .pointerAbsolute:
      state.pointer += 1
      _ = scene.moveTo(Int(e.x), Int(e.y))
      if let view, let c = chooser {
        var out = e
        out.x = Int32(scene.pointer.x - c.x)
        out.y = Int32(scene.pointer.y - c.y)
        view.deliver(out)
      }
    case .buttonDown, .buttonUp:
      state.pointer += 1
      state.buttons += 1
      if let view, let c = chooser, c.contains(scene.pointer.x, scene.pointer.y) || e.kind == .buttonUp {
        var out = e
        out.x = Int32(scene.pointer.x - c.x)
        out.y = Int32(scene.pointer.y - c.y)
        view.deliver(out)
      }
      if e.code == 1 { state.prompted(scene.promptButton(down: e.kind == .buttonDown, now: Clock.monotonic())) }
    case .wheel:
      state.pointer += 1
      if let view, let c = chooser, c.contains(scene.pointer.x, scene.pointer.y) { view.deliver(e) }
    case .lost:
      break  // Radharc's own marker, never read from a device
    }
    state.wake()
    return
  }
  switch e.kind {
  case .keyDown, .keyUp:
    state.keys += 1
    // Chords first (D116): a holder's chord goes to it and nowhere else.
    if chordTaken(e, state) { break }
    // Escape cancels a drag, and goes no further.
    if scene.drag != nil && e.code == 0x29 {
      if e.kind == .keyDown { state.apply(scene.cancelDrag()) }
      break
    }
    if let ws = state.window(scene.focused) {
      ws.deliver(e)
      if e.kind == .keyDown {
        if ws.keyAt == nil { ws.keyAt = (state.latches, Clock.monotonic()) }
        // A repeat is the press again, not the user's doing in this window: it never counts as input.
        if e.flags & InputEvent.isRepeat == 0 {
          scene.gave(ws.id)
          state.inputReached(ws.id)
        }
      }
    }
  case .pointerMotion:
    state.pointer += 1
    state.apply(scene.moveBy(Int(e.ax), Int(e.ay)))
    pointerToWindow(e, state)
  case .pointerAbsolute:
    // The mouse's pixels: the screen is the framebuffer both know.
    state.pointer += 1
    state.apply(scene.moveTo(Int(e.x), Int(e.y)))
    pointerToWindow(e, state)
  case .buttonDown, .buttonUp:
    state.pointer += 1
    state.buttons += 1
    if e.code == 1 {
      state.apply(scene.button(down: e.kind == .buttonDown, at: e.time != 0 ? e.time : Clock.monotonic()))
    } else if e.kind == .buttonDown {
      state.apply(scene.select())
    }
    pointerToWindow(e, state)
  case .wheel:
    state.pointer += 1
    pointerToWindow(e, state)
  case .lost:
    break
  }
  state.noteChanges()
  state.wake()
}

func pointerToWindow(_ e: InputEvent, _ state: State) {
  guard let t = state.scene.pointerTarget() else { return }
  var out = e
  if e.kind == .pointerMotion || e.kind == .pointerAbsolute || e.kind == .buttonDown || e.kind == .buttonUp {
    out.kind = e.kind == .pointerMotion ? .pointerAbsolute : e.kind
    out.x = Int32(t.x)
    out.y = Int32(t.y)
  }
  guard let ws = state.window(t.window) else { return }
  ws.deliver(out)
  if e.kind == .buttonDown {
    state.scene.gave(ws.id)
    state.inputReached(ws.id)
  }
}

/// The popups for `status` (D200): how many, and a line each, bottom to top: its owner's id and its content's place and
/// size on the screen. A cascaded menu has a popup for each of its levels.
func popupsText(_ scene: Scene) -> String {
  let popups = scene.windows.filter { $0.popupOf != nil }
  var out = "popups \(popups.count)\n"
  for p in popups {
    out += "popup \(p.popupOf ?? 0) \(p.content.x) \(p.content.y) \(p.content.width) \(p.content.height)\n"
  }
  return out
}

/// The mailbox windows for `status` (D184): how many, the presents they had replaced, and a line each, its presents
/// taken and replaced. Under the state's lock.
func mailboxStatus(_ state: State) -> String {
  let mailbox = state.windows.filter { $0.presents.mode == .mailbox }
  var out = "mailbox windows \(mailbox.count) replaced \(state.replacedPresents)\n"
  for ws in mailbox { out += "mailbox \(ws.id) presents \(ws.presents.taken) replaced \(ws.presents.replaced)\n" }
  return out
}

/// The latch's timing for `status`: medians and maxima of recent frames.
func timing(_ state: State, _ admission: String) -> String {
  func stat(_ v: [Int64]) -> String {
    guard !v.isEmpty else { return "-" }
    let s = v.sorted()
    return "median \(s[s.count / 2] / 1000) us max \(s[s.count - 1] / 1000) us"
  }
  return "vblank \(state.clock.locked ? "display" : "synthetic") \(state.period) ns\nlatch \(admission)\nlatches \(state.latches)\n"
    + "late \(stat(state.lateness))\nshown \(stat(state.shownAfter))\n"
}

/// The most samples one read of `pixel`'s area gives (seven bytes each, so a read fits one of Node's).
let pixelSamples = 4096
/// The frames whose damage `pixel` keeps, to say since when an area is unchanged.
let damageKept = 64

/// `pixel`'s area, under the lock: `frame N settled` or `frame N pending` (a change or a present not yet on the screen), then a line for
/// each row of samples, six hex digits each. All from the frame shown now, the one `status` counts as `frames N`; black where the
/// shadow's rules hide a pixel.
func areaText(_ state: State, _ p: (x: Int, y: Int, width: Int, height: Int, cols: Int, rows: Int)) -> String {
  let pending = !state.scene.damage.isEmpty || state.windows.contains { !$0.presents.queue.isEmpty }
  let digits = Array("0123456789abcdef".utf8)
  // The frame from which the area has been as it is now: the last whose damage touched it, or, past the damage kept, the oldest kept.
  let area = Radharc.Rect(x: p.x, y: p.y, width: p.width, height: p.height)
  var since = state.damaged.count == damageKept ? state.damaged[0].frame : 0
  for d in state.damaged where !d.rect.intersection(area).isEmpty { since = d.frame }
  var out = Array("frame \(state.frames) \(pending ? "pending" : "settled") since \(since)\n".utf8)
  out.reserveCapacity(out.count + p.cols * p.rows * 6 + p.rows)
  for r in 0..<p.rows {
    let y = p.y + (p.height - 1) * r / max(p.rows - 1, 1)
    for c in 0..<p.cols {
      let x = p.x + (p.width - 1) * c / max(p.cols - 1, 1)
      let hidden = state.shadowSecurity.hidesPixel(x, y, locked: state.scene.locked, panel: state.scene.promptLayout?.panel)
      let v = hidden ? 0 : state.framebuffer.shown(x: x, y: y) ?? 0
      for shift in stride(from: 20, through: 0, by: -4) { out.append(digits[Int((v >> UInt32(shift)) & 0xF)]) }
    }
    out.append(0x0A)
  }
  return String(decoding: out, as: UTF8.self)
}

func hexColor(_ p: UInt32) -> String {
  let digits = Array("0123456789abcdef".utf8)
  var out: [UInt8] = []
  for shift in stride(from: 20, through: 0, by: -4) { out.append(digits[Int((p >> UInt32(shift)) & 0xF)]) }
  return String(decoding: out, as: UTF8.self)
}

/// The console: Athanor's log (Embedded Swift's `print` wants a libc `putchar`).
func print(_ text: String) { Log.write(text + "\n") }

/// The faces in the boot image's lib/fonts/FAMILY/FACE.ttf (or .otf).
func bootFaces(_ boot: Bootfs) -> [OpenType.Font] {
  var out: [OpenType.Font] = []
  for f in boot.files(prefix: "lib/fonts/") where f.name.utf8.reversed().starts(with: ".ttf".utf8.reversed())
    || f.name.utf8.reversed().starts(with: ".otf".utf8.reversed()) {
    if let font = try? OpenType.Font(boot.bytes(offset: f.offset, length: f.length)) { out.append(font) }
  }
  return out
}
