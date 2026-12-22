// [BM] Radharc's servers on Athanor: the compositor, its windows and the window list, each a channel of its own whose events leave when its
// server is woken.
import IPC
import Node
import Radharc
import Sys
import UICore

struct WindowSession: RadharcIPC.WindowHandler {
  let state: State
  let ws: WindowState
  let end: WindowEnd
  /// Who opened the window (its images are counted with its others), and whether it may take the desktop's role or a panel's (`windows shell`).
  let client: String
  var shell = false

  /// What a client may hold: images a window shares, the bytes of one (stride by height by 4), and windows (views and
  /// popups too) of one client.
  static let maxImages = 64
  static let maxImageBytes = 128 << 20
  static let maxWindows = 128

  func setTitle(_ title: String) {
    state.lock.withLock {
      if let w = state.scene.window(ws.id) {
        state.scene.add(damage: w.frame)
        w.title = title
        state.noteChanges()
        state.wake()
      }
    }
  }

  func addImage(id: UInt32, vmo: consuming Handle, width: UInt32, height: UInt32, stride: UInt32,
                fence: consuming Handle, signal: consuming Handle) throws(RadharcIPC.WindowError)
  {
    let widest = ImageExtent.limit(renderer: nil)
    guard id != 0, id != Scene.clockImage, width > 0, height > 0, stride >= width, Int(width) <= widest, Int(height) <= widest else {
      throw .invalid
    }
    let bytes = Int(stride) * Int(height) * 4
    guard bytes <= Self.maxImageBytes else { throw .invalid }
    // A new id is one more image; an old one is replaced.
    guard state.lock.withLock({ ws.images.count < Self.maxImages || ws.images.contains { $0.id == id } }) else {
      throw .unavailable
    }
    guard let memory = try? Memory.info(vmo), !memory.resizable, !memory.paged, Int(memory.pages) * 4096 >= bytes,
      let mapping = try? Mapping(vmo, length: UInt64((bytes + 4095) & ~4095), writable: false),
      let counter = try? Counter(memory: fence, signal: signal)
    else {
      throw .invalid
    }
    var pixels = unsafe Pixels(unsafe: mapping.address, width: Int(width), height: Int(height), stride: Int(stride))
    // The VMO too, which the ImageState keeps, for a GPU renderer that samples the image where it lies.
    pixels.vmo = UInt32(truncatingIfNeeded: vmo.raw)
    pixels.source = state.lock.withLock { () -> UInt64 in
      ImageState.sources += 1
      return ImageState.sources
    }
    let image = ImageState(id: id, bytes: bytes, vmo: vmo, mapping: mapping, fence: counter)
    let admitted = state.lock.withLock { () -> Bool in
      var count = 0, held = 0
      for other in state.windows where state.scene.window(other.id).map({ same($0.owner, client) }) ?? false {
        for i in other.images where !(other.id == ws.id && i.id == id) {
          count += 1
          held += i.bytes
        }
      }
      guard ImageBudget.admits(count: count, bytes: held, adding: bytes) else { return false }
      ws.images.removeAll { $0.id == id }
      state.scene.window(ws.id)?.images.removeAll { $0.id == id }
      ws.images.append(image)
      state.scene.window(ws.id)?.images.append((id, pixels))
      return true
    }
    guard admitted else { throw .unavailable }
  }

  func removeImage(id: UInt32) {
    state.lock.withLock {
      // Shown: free from that present on (it's read no more).
      if let r = ws.presents.remove(image: id) { state.apply([r], ws) }
      ws.images.removeAll { $0.id == id }
      state.scene.window(ws.id)?.images.removeAll { $0.id == id }
    }
  }

  func tagImage(id: UInt32, tag: RadharcIPC.PixelTag) throws(RadharcIPC.WindowError) {
    // Only sRGB is composed until each output has its colour (D110).
    guard tag.transfer == .srgb else { throw .transfer }
    guard tag.primaries == .bt709 else { throw .primaries }
    let found = state.lock.withLock { state.scene.tag(window: ws.id, image: id, alpha: tag.alpha) }
    guard found else { throw .noImage }
  }

  func setFullscreen(_ on: Bool) throws(RadharcIPC.WindowError) {
    try change { state.scene.setFullscreen(ws.id, on) }
  }

  func present(seq: UInt64, width: UInt32, height: UInt32, layers: [RadharcIPC.Layer], damage: [RadharcIPC.Area],
               acquire: Int64, number: Int64) throws(RadharcIPC.WindowError)
  {
    let d: Radharc.Rect? = damage.isEmpty ? nil : damage.dropFirst().reduce(rect(damage[0])) { $0.union(rect($1)) }
    let q = QueuedPresent(seq: seq, size: (Int(width), Int(height)),
                          layers: layers.map { Layer(image: $0.image, color: $0.color, rect: rect($0.area)) }, damage: d,
                          acquire: acquire, number: number, used: layers.map { $0.image }.filter { $0 != 0 })
    let taken = state.lock.withLock { () -> Bool in
      var q = q
      q.theme = ws.drawingTheme
      // A mailbox window's presents before the newest drawn are replaced here, their images free at once.
      var releases: [ImageRelease] = []
      let before = ws.presents.replaced
      guard ws.presents.take(q, drawn: { state.isDrawn($0, ws) }, releases: &releases) else { return false }
      state.apply(releases, ws)
      state.replacedPresents += ws.presents.replaced - before
      if let k = ws.keyAt, ws.keyDrawn == nil { ws.keyDrawn = Clock.monotonic() - k.time }
      return true
    }
    guard taken else { throw .noCredit }
    state.wake()
  }

  func place(x: Int32, y: Int32) throws(RadharcIPC.WindowError) {
    try change { state.scene.place(ws.id, x: Int(x), y: Int(y)) }
  }

  func setRole(_ role: RadharcIPC.WindowRole) throws(RadharcIPC.WindowError) {
    // The desktop's role is the shell's (`grant windows shell`); giving it up is anyone's.
    guard shell || role != .desktop else { throw .unavailable }
    try change { state.scene.setDesktop(ws.id, role == .desktop) }
  }

  func setPanel(_ on: Bool) throws(RadharcIPC.WindowError) {
    guard shell || !on else { throw .unavailable }
    try change { state.scene.setPanel(ws.id, on) }
  }

  func openPopup(title: String, x: Int32, y: Int32, width: UInt32, height: UInt32)
    throws(RadharcIPC.WindowError) -> RadharcIPC.Opened
  {
    guard width >= 1, height >= 1, Int(width) <= state.scene.width, Int(height) <= state.scene.height else {
      throw .invalid
    }
    return try startWindow(state: state, client: client, title: title, width: width, height: height,
                           kind: .popup(owner: ws.id, x: Int(x), y: Int(y)), shell: shell)
  }

  func setPopupArea(x: Int32, y: Int32, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) {
    guard width >= 1, height >= 1, Int(width) <= state.scene.width, Int(height) <= state.scene.height else {
      throw .invalid
    }
    try change { state.scene.setPopupArea(ws.id, x: Int(x), y: Int(y), width: Int(width), height: Int(height)) }
  }

  func listID() -> UInt32 { ws.id }

  func choose(mode: RadharcIPC.ChooseMode, types: [String], name: String) throws(RadharcIPC.WindowError) {
    // One at a time: asked, or chosen and not yet taken.
    let already = state.lock.withLock { state.choosers.contains { $0.window == ws.id } || ws.chosenFile != 0 }
    if already { throw .invalid }
    let hasChooser = state.chooserLock.withLock {
      guard state.chooser != nil else { return state.chooserOut }
      return true
    }
    guard hasChooser else { throw .unavailable }
    let (w, h, app, qid) = state.lock.withLock {
      let out = state.scene.promptOutput
      let k = PromptLayout.scale(ui: out.scale)
      let cw = max(1, min(PromptLayout.width * k, out.area.width) - 2 * PromptLayout.margin * k)
      let a = state.scene.window(ws.id)?.app ?? ""
      return (UInt32(cw), UInt32(PromptLayout.chooserHeight * k), a.isEmpty ? client : a, state.scene.newPromptID())
    }
    var viewID: UInt32 = 0
    var opened: RadharcIPC.Opened? = try startWindow(state: state, client: "tracker",
                                                     title: mode == .save ? "Save File" : "Open File",
                                                     width: w, height: h, kind: .view, onID: { viewID = $0 })
    guard let view = opened.take() else { throw .unavailable }
    state.lock.withLock {
      let q = PromptQuestion(choosing: mode == .save, id: qid, asker: client, app: app, types: types, view: viewID)
      state.choosers.append(ChooserAsk(id: qid, window: ws.id, view: viewID))
      state.asked += 1
      state.scene.ask(q, now: Clock.monotonic())
      state.wake()
    }
    state.tellChooser(ChooserJob(id: qid, view: view, mode: mode, types: types, name: name, app: app))
  }

  func takeChosen() throws(RadharcIPC.WindowError) -> Handle {
    let raw = state.lock.withLock { () -> UInt64 in
      let r = ws.chosenFile
      ws.chosenFile = 0
      return r
    }
    guard raw != 0 else { throw .unavailable }
    return Handle(raw: raw)
  }

  /// Radharc draws the time in `area` of this window's content (D114);
  /// an empty area takes it away.
  func drawnIn(generation: UInt64) { state.lock.withLock { ws.drawingTheme = generation } }

  func showClock(area: RadharcIPC.Area, hours24: Bool) throws(RadharcIPC.WindowError) {
    guard area.width >= 0, area.height >= 0, area.width <= 8192, area.height <= 8192 else { throw .invalid }
    state.lock.withLock {
      let shown = area.width > 0 && area.height > 0
      state.scene.setClock(ws.id, area: shown ? rect(area) : nil, hours24: hours24)
      ws.clockFaces = []
      ws.clockAsked = []
      state.tick(Clock.monotonic())
      state.refreshClocks()
      state.wake()
    }
  }

  func acceptDrag(types: [String]) {
    state.lock.withLock {
      state.scene.acceptDrag(ws.id, types: types)
      state.wake()
    }
  }

  func setApp(_ name: String) {
    // Spatial memory (D116): the app's first window opens where its last
    // one closed, read off the lock.
    // (Read by the desk's worker, not here: this is the dispatcher's thread, which serves every client.)
    state.lock.withLock {
      guard let w = state.scene.window(ws.id), !w.app.utf8.elementsEqual(name.utf8) else { return }
      w.app = name
      if !name.isEmpty { state.desk.ask(.place(window: ws.id, app: name)) }
      state.noteChanges()
      state.wake()
    }
  }

  /// Shows the view whose token this is (a channel end whose peer is the
  /// end Radharc kept) at `area` of this window's content.
  func embed(_ token: consuming Handle, id: UInt32, area: RadharcIPC.Area) throws(RadharcIPC.WindowError) {
    guard area.width > 0, area.height > 0, area.width <= 8192, area.height <= 8192,
      let mapping = try? Mapping(token, length: UInt64(WindowInput.memoryBytes), writable: false)
    else { throw .invalid }
    // The view whose input Memory this is: a fresh value written to each view's marker word shows through the token only on its own.
    let probe = mapping.base + UInt64(WindowInput.markerOffset)
    let found = state.lock.withLock { () -> UInt32? in
      for v in state.windows where state.scene.window(v.id)?.isView == true {
        state.markers &+= 1
        let mark = UInt64(bitPattern: Clock.monotonic()) ^ (state.markers << 48) ^ 0x9e37_79b9_7f4a_7c15
        store64(v.io.marker, mark)
        if ath_load64(probe) == mark { return v.id }
      }
      return nil
    }
    guard let view = found else { throw .invalid }
    try change { state.scene.embed(host: ws.id, view: view, id: id, area: rect(area)) }
  }

  func placeEmbedding(id: UInt32, area: RadharcIPC.Area) throws(RadharcIPC.WindowError) {
    guard area.width > 0, area.height > 0, area.width <= 8192, area.height <= 8192 else { throw .invalid }
    try change { state.scene.placeEmbedding(host: ws.id, id: id, area: rect(area)) }
  }

  func unembed(id: UInt32) {
    state.lock.withLock {
      state.scene.unembed(host: ws.id, id: id)
      state.noteChanges()
      state.wake()
    }
  }

  /// A change to the scene: its effects (nil: no such window) applied.
  func change(_ verb: () -> [SceneEffect]?) throws(RadharcIPC.WindowError) {
    let ok = state.lock.withLock { () -> Bool in
      guard let effects = verb() else { return false }
      state.apply(effects)
      state.noteChanges()
      state.wake()
      return true
    }
    guard ok else { throw .invalid }
  }

  func setLatency(frames: UInt32) throws(RadharcIPC.WindowError) {
    guard frames >= 1 && frames <= 3 else { throw .invalid }
    state.lock.withLock { ws.presents.latency = Int(frames) }
  }

  func setPresentMode(_ mode: RadharcIPC.PresentMode) {
    state.lock.withLock { ws.presents.mode = mode }
  }

  func setLimits(flags: UInt32, minWidth: UInt32, minHeight: UInt32) throws(RadharcIPC.WindowError) {
    // A least that no screen could hold is no least.
    guard Int(minWidth) <= state.scene.width, Int(minHeight) <= state.scene.height else { throw .invalid }
    try change { state.scene.setLimits(ws.id, flags: flags, minWidth: Int(minWidth), minHeight: Int(minHeight)) }
  }

  /// The client draws at the UI scale (D203): it hears a `scaling` before each configure from now on, and one now.
  func heard(events: UInt32) {
    state.lock.withLock {
      ws.flow.heard(events)
      ws.flow.counted(Int(ws.flow.unheard) - Int(events))
      if ws.server != 0 { state.dispatcher.wake(ws.server) }
    }
  }

  func acceptScaling() {
    state.lock.withLock {
      ws.aware = true
      ws.sendLast = true
      if ws.server != 0 { state.dispatcher.wake(ws.server) }
    }
  }
}

struct WindowsSession: RadharcIPC.WindowsHandler {
  let state: State
  let end: SubscriberEnd
  /// Its client, as the launcher named it, and whether its manifest grants `windows manage`. Without it a client sees
  /// and works on the windows it owns, and none of the desk's verbs are its.
  let client: String
  let manage: Bool
  var key: UInt64 { end.key }

  /// Whether the client may see and work on window `id` (under the lock). Two programs of one name share an owner.
  func mine(_ id: UInt32) -> Bool {
    manage || state.scene.window(id).map { same($0.owner, client) } == true
  }

  /// `news` as this client may see it (the list the subscribers are told of, held back to its own windows).
  func visible(_ news: [RadharcIPC.WindowInfo]) -> [RadharcIPC.WindowInfo] {
    manage ? news : state.lock.withLock { news.filter { id in state.scene.window(id.id).map { same($0.owner, client) } == true } }
  }

  /// One `changed` for this connection: now if the list changed since it last heard, else at the next change.
  /// A connection that never asks is sent nothing, so one that only calls never fills with events.
  func watch() {
    state.lock.withLock {
      guard let i = state.subscribers.firstIndex(where: { $0.key == key }) else { return }
      state.subscribers[i].asked = true
      if state.subscribers[i].sent != state.listGeneration { state.dispatcher.wake(state.subscribers[i].server) }
    }
  }

  func list() -> [RadharcIPC.WindowInfo] { state.lock.withLock { state.windowList().filter { mine($0.id) } } }

  func entries() -> [RadharcIPC.WindowEntry] {
    state.lock.withLock {
      state.scene.windows.filter { !$0.isView && $0.popupOf == nil && mine($0.id) }.map { w in
        RadharcIPC.WindowEntry(id: w.id, title: w.title, app: w.app,
                               area: RadharcIPC.Area(x: Int32(w.content.x), y: Int32(w.content.y),
                                                     width: Int32(w.content.width), height: Int32(w.content.height)),
                               focused: w.id == state.scene.focused, desktop: w.desktop, panel: w.panel)
      }
    }
  }

  func move(id: UInt32, x: Int32, y: Int32) throws(RadharcIPC.WindowError) {
    try change(id) { state.scene.move(id, x: Int(x), y: Int(y)) }
  }

  func resize(id: UInt32, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) {
    guard width >= 16, height >= 16, width <= 8192, height <= 8192 else { throw .invalid }
    try change(id) { state.scene.resize(id, width: Int(width), height: Int(height)) }
  }

  func top(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.top(id) } }

  func hide(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.hide(id) } }
  func show(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.show(id) } }
  func close(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.requestClose(id) } }
  func zoom(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.zoom(id) } }
  func hidden() -> [UInt32] {
    state.lock.withLock { state.scene.windows.filter { $0.hidden && mine($0.id) }.map { $0.id } }
  }

  // D116's verbs, as `ctl`'s words: the desk's, so `manage`'s.
  func workspaces() -> [RadharcIPC.WorkspaceInfo] { manage ? state.lock.withLock { state.scene.workspaceInfos() } : [] }
  func workspace(_ number: UInt32) throws(RadharcIPC.WindowError) { try verb("workspace \(number)") }
  func send(id: UInt32, to number: UInt32) throws(RadharcIPC.WindowError) { try verb("send \(number) \(id)") }
  func setMode(_ number: UInt32, _ mode: RadharcIPC.WorkspaceMode) throws(RadharcIPC.WindowError) {
    try verb("mode \(mode == .tile ? "tile" : "space") \(number)")
  }
  func act(_ verb: String) throws(RadharcIPC.WindowError) { try self.verb("act " + verb) }
  func verb(_ words: String) throws(RadharcIPC.WindowError) {
    guard manage, state.lock.withLock({ deskVerb(words, state) }) else { throw .invalid }
  }

  /// A verb on window `id`, if it is the client's: its effects (nil: no such window) applied.
  func change(_ id: UInt32, _ verb: () -> [SceneEffect]?) throws(RadharcIPC.WindowError) {
    let done = state.lock.withLock { () -> Bool in
      guard mine(id), let effects = verb() else { return false }
      state.apply(effects)
      state.noteChanges()
      state.wake()
      return true
    }
    guard done else { throw .invalid }
  }
}

// MARK: Windows

enum WindowKind {
  case normal
  case view
  case popup(owner: UInt32, x: Int, y: Int)
}

/// The window `id` ended (its channel closed, or never served): out of the scene, its pieces freed.
func closeWindow(_ state: State, _ id: UInt32) {
  state.lock.withLock {
    if let w = state.scene.window(id) { keepFrame(w, state) }
    state.apply(state.scene.close(id))
    if let ws = state.windows.first(where: { $0.id == id }) {
      if ws.chosenFile != 0 { _ = Handle(raw: ws.chosenFile) }
    }
    for c in state.choosers where c.window == id || (c.view == id && !c.confirming) {
      state.scene.withdraw(c.id, now: Clock.monotonic())
      state.finishChooser(c, file: nil)
    }
    state.choosers.removeAll { $0.window == id || ($0.view == id && !$0.confirming) }
    state.windows.removeAll { $0.id == id }
    state.noteChanges()
    state.wake()
  }
}

/// Held by a window's server: when the client closes it, the window goes.
final class WindowEnd: @unchecked Sendable {
  let state: State
  let id: UInt32
  init(state: State, id: UInt32) { self.state = state; self.id = id }
  deinit { closeWindow(state, id) }
}

/// Opens a window of `kind` for `client`: its scene window, its input ring (a Memory with the doorbell's word) and its server; the first configure
/// goes back in the reply.
func startWindow(state: State, client: String, title: String, width: UInt32, height: UInt32, kind: WindowKind,
                 shell: Bool = false, onID: ((UInt32) -> Void)? = nil) throws(RadharcIPC.WindowError) -> RadharcIPC.Opened
{
  var refused = false
  do throws(Status) {
    let memory = try Memory.create(pages: UInt64(WindowInput.memoryBytes / 4096))
    let mapping = try Mapping(memory, length: UInt64(WindowInput.memoryBytes))
    let shared = try memory.duplicate(Rights.mapRead | Rights.mapWrite | Rights.grant)
    let signal = try Signal.create()
    let theirs = try signal.duplicate(Rights.wait | Rights.grant)
    guard let io = InputOut(mapping: mapping, doorbell: signal) else { throw Status.invalid }
    let channel = try state.dispatcher.pair()
    let opened = state.lock.withLock { () -> (WindowState, RadharcIPC.Configure)? in
      // A client may hold only so many windows (views and popups too).
      guard state.scene.windows.filter({ same($0.owner, client) }).count < WindowSession.maxWindows else { return nil }
      let made: (SceneWindow, [SceneEffect])?
      switch kind {
      case .normal: made = state.scene.open(title: title, width: Int(width), height: Int(height))
      case .view: made = state.scene.openView(title: title, width: Int(width), height: Int(height))
      case .popup(let owner, let x, let y):
        made = state.scene.openPopup(owner: owner, title: title, x: x, y: y, width: Int(width), height: Int(height))
      }
      guard let (w, effects) = made else { return nil }
      w.owner = client
      let ws = WindowState(id: w.id, io: io)
      state.windows.append(ws)
      state.apply(effects)
      let first = ws.pending.removeFirst()  // the first configure goes back in the reply
      ws.scalings.removeAll()
      state.noteChanges()
      state.wake()
      return (ws, first)
    }
    guard let (ws, first) = opened else {
      refused = true
      throw Status.unsupported
    }
    onID?(ws.id)
    let server = RadharcIPC.WindowServer(channel: channel.b,
                                         impl: WindowSession(state: state, ws: ws, end: WindowEnd(state: state, id: ws.id),
                                                             client: client, shell: shell))
    let id = try state.dispatcher.add(server) { (s: inout RadharcIPC.WindowServer<WindowSession>) throws(IPCError<Never>) in
      try flushWindow(state, ws, on: s.connection)
    }
    state.lock.withLock {
      ws.server = id
      if !ws.pending.isEmpty || !ws.frames.isEmpty { state.dispatcher.wake(id) }
    }
    return RadharcIPC.Opened(window: channel.a, input: shared, doorbell: theirs, first: first)
  } catch {
    throw refused ? .invalid : .unavailable
  }
}

/// A window's events, sent: what the state kept for its client, as the dispatcher's handler did in Croi.
func flushWindow(_ state: State, _ ws: WindowState, on connection: borrowing IPCServerConnection) throws(IPCError<Never>) {
  var scaling: (aware: Bool, scalings: [RadharcIPC.Scaling], last: RadharcIPC.Scaling, sendLast: Bool) = (false, [], ws.lastScaling, false)
  // Each event is counted before it is written, so that its report can't come first.
  func counted() { state.lock.withLock { ws.flow.sent() } }
  // The ring's count of the events the client hasn't taken is the truth, asked when the client says it read (`heard`, only a wake-up)
  // and when this end has stopped.
  if state.lock.withLock({ ws.flow.needsCount }) {
    let n = connection.unread
    state.lock.withLock { ws.flow.counted(n) }
  }
  let (pending, frames, moves, gone, closeAsked, drags, chosen) = state.lock.withLock {
    () -> ([RadharcIPC.Configure], [RadharcIPC.Frame], [(x: Int32, y: Int32)], [UInt32], Bool, [DragEvent], [Bool]) in
    // A client that isn't reading is sent nothing more; `heard` wakes this again.
    if ws.flow.behind {
      ws.keepLatest()
      return ([], [], [], [], false, [], [])
    }
    scaling = (ws.aware, ws.scalings, ws.lastScaling, ws.sendLast)
    defer {
      ws.pending = []
      ws.scalings = []
      ws.sendLast = false
      ws.frames = []
      ws.moves = []
      ws.viewsGone = []
      ws.closeAsked = false
      ws.drags = []
      ws.chosen = []
    }
    return (ws.pending, ws.frames, ws.moves, ws.viewsGone, ws.closeAsked, ws.drags, ws.chosen)
  }
  for d in drags {
    counted()
    switch d {
    case .over(let types, let x, let y): try RadharcIPC.WindowEventSender.sendDragOver(types: types, x: x, y: y, on: connection)
    case .left: try RadharcIPC.WindowEventSender.sendDragLeft(on: connection)
    case .drop(let types, let x, let y): try RadharcIPC.WindowEventSender.sendDrop(types: types, x: x, y: y, on: connection)
    case .ended(let dropped): try RadharcIPC.WindowEventSender.sendDragEnded(dropped: dropped, on: connection)
    }
  }
  for ch in chosen {
    counted()
    try RadharcIPC.WindowEventSender.sendChosen(ch, on: connection)
  }
  for g in gone {
    counted()
    try RadharcIPC.WindowEventSender.sendViewGone(g, on: connection)
  }
  // The configure in force again, for a client that has just asked to hear its scale (D203); then each configure, its scale first.
  if scaling.aware && scaling.sendLast && !pending.contains(where: { $0.seq == scaling.last.seq }) {
    counted()
    try RadharcIPC.WindowEventSender.sendScaling(scaling.last, on: connection)
  }
  for c in pending {
    if scaling.aware, let k = scaling.scalings.last(where: { $0.seq == c.seq }) ?? (scaling.last.seq == c.seq ? scaling.last : nil) {
      counted()
      try RadharcIPC.WindowEventSender.sendScaling(k, on: connection)
    }
    counted()
    try RadharcIPC.WindowEventSender.sendConfigure(c, on: connection)
  }
  for f in frames {
    counted()
    try RadharcIPC.WindowEventSender.sendFrame(f, on: connection)
  }
  // Only where it is now.
  if let m = moves.last {
    counted()
    try RadharcIPC.WindowEventSender.sendMoved(x: m.x, y: m.y, on: connection)
  }
  if closeAsked {
    counted()
    try RadharcIPC.WindowEventSender.sendCloseRequested(on: connection)
  }
}

// MARK: The compositor

struct CompositorSession: RadharcIPC.CompositorHandler {
  let state: State
  /// Who this connection is (each client has its own tree).
  let client: String
  /// Whether its manifest grants `windows shell`: its windows may take the desktop's or a panel's role.
  var shell = false

  func screen() -> RadharcIPC.ScreenInfo {
    state.lock.withLock {
      RadharcIPC.ScreenInfo(width: UInt32(state.scene.width), height: UInt32(state.scene.height),
                            windows: UInt32(state.windows.count))
    }
  }

  func open(title: String, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) -> RadharcIPC.Opened {
    guard width >= 16, height >= 16, Int(width) <= state.scene.width, Int(height) <= state.scene.height else {
      throw .invalid
    }
    return try startWindow(state: state, client: client, title: title, width: width, height: height, kind: .normal, shell: shell)
  }

  /// A view (M6j): a window shown only where another embeds its token, a read-only copy of its input Memory.
  func openView(title: String, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) -> RadharcIPC.Opened {
    guard width >= 1, height >= 1, width <= 8192, height <= 8192 else { throw .invalid }
    return try startWindow(state: state, client: client, title: title, width: width, height: height, kind: .view, shell: shell)
  }
}

// MARK: The windows list

/// Held by a `windows` server: when its client goes, so does the subscriber.
final class SubscriberEnd: @unchecked Sendable {
  let state: State
  let key: UInt64
  init(state: State, key: UInt64) { self.state = state; self.key = key }
  deinit {
    let state = self.state, key = self.key
    state.lock.withLock { state.subscribers.removeAll { $0.key == key } }
  }
}

/// Serves `windows` on `channel`: a subscriber, told of changes to the list.
func serveWindows(_ state: State, _ channel: consuming Handle, client: String, manage: Bool) throws(Status) {
  let key = state.lock.withLock { () -> UInt64 in
    state.nextSubscriber += 1
    return state.nextSubscriber
  }
  let session = WindowsSession(state: state, end: SubscriberEnd(state: state, key: key), client: client, manage: manage)
  let id = try state.dispatcher.add(RadharcIPC.WindowsServer(channel: channel, impl: session)) {
    (s: inout RadharcIPC.WindowsServer<WindowsSession>) throws(IPCError<Never>) in
    let news = state.lock.withLock { () -> [RadharcIPC.WindowInfo]? in
      guard let i = state.subscribers.firstIndex(where: { $0.key == key }),
        state.subscribers[i].asked, state.subscribers[i].sent != state.listGeneration
      else { return nil }
      state.subscribers[i].asked = false
      state.subscribers[i].sent = state.listGeneration
      return state.listed
    }
    if let news { try RadharcIPC.WindowsEventSender.sendChanged(session.visible(news), on: s.connection) }
  }
  state.lock.withLock {
    if state.listed.isEmpty { state.listed = state.windowList() }
    state.subscribers.append((key, id, state.listGeneration, false))
  }
}
