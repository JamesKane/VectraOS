// [BM] Radharc's sessions on Athanor: one endpoint speaks Node (the tree) and the compositor's protocols; a request goes to the
// protocol its session's node names. Windows are nodes of their own (minted as capabilities); their events leave on the session's ring.
import IPC
import Node
import Radharc
import Sys
import UICore

struct WindowSession: RadharcIPC.WindowHandler {
  let state: State
  /// The window the request came on (its node), its client, and whether it may take the desktop's role or a panel's (`windows shell`).
  var info: RouteInfo { state.route(ipcCurrent.node) ?? RouteInfo.none }
  var ws: WindowState { state.windows.first { $0.id == info.window } ?? state.dead }
  var client: String { info.client }
  var shell: Bool { info.shell }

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
      guard state.chooser != nil else { return false }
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
    let started = state.chooserLock.withLock { () -> Bool in
      guard let view = opened.take(), state.chooser != nil else { return false }
      return (try? state.chooser!.begin(id: qid, view: view, mode: mode, types: types, name: name, app: app)) != nil
    }
    guard started else {
      state.lock.withLock {
        state.apply(state.scene.close(viewID))
        state.windows.removeAll { $0.id == viewID }
      }
      throw .unavailable
    }
    state.lock.withLock {
      let q = PromptQuestion(choosing: mode == .save, id: qid, asker: client, app: app, types: types, view: viewID)
      state.choosers.append(ChooserAsk(id: qid, window: ws.id, view: viewID))
      state.asked += 1
      state.scene.ask(q, now: Clock.monotonic())
      state.wake()
    }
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
      if ws.server != 0 { state.notify(ws.server) }
    }
  }

  func acceptScaling() {
    state.lock.withLock {
      ws.aware = true
      ws.sendLast = true
      if ws.server != 0 { state.notify(ws.server) }
    }
  }
}

struct WindowsSession: RadharcIPC.WindowsHandler {
  let state: State
  /// Its client, as the launcher named it, and whether its manifest grants `windows manage`. Without it a client sees
  /// and works on the windows it owns, and none of the desk's verbs are its.
  var info: RouteInfo { state.route(ipcCurrent.node) ?? RouteInfo.none }
  var client: String { info.client }
  var manage: Bool { info.manage }
  var key: UInt64 { ipcCurrent.session }

  /// Whether the client may see and work on window `id` (under the lock). Two programs of one name share an owner.
  func mine(_ id: UInt32) -> Bool {
    manage || state.scene.window(id).map { same($0.owner, client) } == true
  }

  /// `news` as this client may see it (the list the subscribers are told of, held back to its own windows).
  func visible(_ news: [RadharcIPC.WindowInfo]) -> [RadharcIPC.WindowInfo] {
    Self.visible(state, news, client: client, manage: manage)
  }

  static func visible(_ state: State, _ news: [RadharcIPC.WindowInfo], client: String, manage: Bool) -> [RadharcIPC.WindowInfo] {
    manage ? news : state.lock.withLock { news.filter { id in state.scene.window(id.id).map { same($0.owner, client) } == true } }
  }

  /// One `changed` for this connection: now if the list changed since it last heard, else at the next change.
  /// A connection that never asks is sent nothing, so one that only calls never fills with events.
  func watch() {
    state.lock.withLock {
      guard let i = state.subscribers.firstIndex(where: { $0.key == key }) else { return }
      state.subscribers[i].asked = true
      if state.subscribers[i].sent != state.listGeneration { state.notify(state.subscribers[i].server) }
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

// MARK: Routes: which protocol a session's node speaks

enum Route: UInt64 {
  case tree = 0, compositor, window, windows, shortcuts, capture, chooserProvider, layoutProvider
}

/// What a node is for: its protocol, its client, the grants that matter, and for a window its id.
struct RouteInfo {
  var node: UInt64
  var route: Route
  var client: String
  var manage = false
  var shell = false
  var window: UInt32 = 0
  static let none = RouteInfo(node: 0, route: .tree, client: "")
}

extension State {
  func route(_ node: UInt64) -> RouteInfo? {
    routesLock.lock(); defer { routesLock.unlock() }
    for r in routes where r.node == node { return r }
    return nil
  }

  func addRoute(_ r: RouteInfo) {
    routesLock.lock(); defer { routesLock.unlock() }
    routes.removeAll { $0.node == r.node }
    routes.append(r)
  }

  func dropRoute(_ node: UInt64) {
    routesLock.lock(); defer { routesLock.unlock() }
    routes.removeAll { $0.node == node }
  }
}

/// Events leave a server's state on a thread of its own: `notify(session)` says one has something to send, and the body registered for the
/// session runs there, off every lock (what the dispatcher's wake did in Croi).
final class Flusher: @unchecked Sendable {
  let lock = Lock()
  var queue: [UInt64] = []
  var bodies: [(session: UInt64, body: () -> Void)] = []
  let bell: Counter

  init() throws(Status) { bell = try Counter.create() }

  func notify(_ session: UInt64) {
    lock.lock()
    if !queue.contains(session) { queue.append(session) }
    lock.unlock()
    try? bell.add(1)
  }

  func register(_ session: UInt64, _ body: @escaping () -> Void) {
    lock.lock(); defer { lock.unlock() }
    bodies.removeAll { $0.session == session }
    bodies.append((session, body))
  }

  func drop(_ session: UInt64) {
    lock.lock(); defer { lock.unlock() }
    bodies.removeAll { $0.session == session }
    queue.removeAll { $0 == session }
  }

  func run() {
    var seen: Int64 = 0
    while true {
      _ = try? bell.wait(until: seen + 1)
      seen = bell.read()
      while true {
        lock.lock()
        let next = queue.isEmpty ? nil : queue.removeFirst()
        let body = next.flatMap { id in bodies.first { $0.session == id }?.body }
        lock.unlock()
        guard next != nil else { break }
        if let body { body() }
      }
    }
  }
}

// MARK: Windows

enum WindowKind {
  case normal
  case view
  case popup(owner: UInt32, x: Int, y: Int)
}

/// The window `id` ended (its session went, or it never attached): out of the scene, its pieces freed.
func closeWindow(_ state: State, _ id: UInt32) {
  state.lock.withLock {
    if let w = state.scene.window(id) { keepFrame(w, state) }
    state.apply(state.scene.close(id))
    if let ws = state.windows.first(where: { $0.id == id }) {
      if ws.chosenFile != 0 { _ = Handle(raw: ws.chosenFile) }
      state.flusher.drop(ws.server)
      state.dropRoute(ws.node)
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

/// Opens a window of `kind` for `client`: its scene window, its input ring (a Memory with the doorbell's word) and a node of its own for the
/// protocol; the capability for that node goes back with the first configure.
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
    let node = state.tree.makeDetached()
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
      ws.node = node.id
      state.windows.append(ws)
      state.addRoute(RouteInfo(node: node.id, route: .window, client: client, manage: false, shell: shell, window: w.id))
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
    guard let service = IPCService.current else { throw Status.invalid }
    let cap = try service.mint(node: node.id)
    return RadharcIPC.Opened(window: cap, input: shared, doorbell: theirs, first: first)
  } catch {
    throw refused ? .invalid : .unavailable
  }
}

/// A window's session attached: its events leave from here on.
func windowAttached(_ state: State, session: UInt64, node: UInt64) {
  state.lock.withLock {
    guard let ws = state.windows.first(where: { $0.node == node }) else { return }
    ws.server = session
    ws.sessions += 1
    state.flusher.register(session) { flushWindow(state, ws) }
    if !ws.pending.isEmpty || !ws.frames.isEmpty { state.notify(session) }
  }
}

/// A window's events, sent: what the state kept for its client, as the dispatcher's handler did in Croi.
func flushWindow(_ state: State, _ ws: WindowState) {
  guard let connection = IPCService.current?.connection(for: ws.server) else { return }
  do throws(IPCError<Never>) {
    var scaling: (aware: Bool, scalings: [RadharcIPC.Scaling], last: RadharcIPC.Scaling, sendLast: Bool) = (false, [], ws.lastScaling, false)
    // Each event is counted before it is written, so that its report can't come first.
    func counted() { state.lock.withLock { ws.flow.sent() } }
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
  } catch {}
}

// MARK: The compositor

struct CompositorSession: RadharcIPC.CompositorHandler {
  let state: State
  var info: RouteInfo { state.route(ipcCurrent.node) ?? RouteInfo.none }
  var client: String { info.client }
  var shell: Bool { info.shell }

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

/// A session of `windows`: the subscriber it is, told of changes to the list.
func windowsAttached(_ state: State, session: UInt64, node: UInt64) {
  guard let info = state.route(node) else { return }
  let client = info.client, manage = info.manage
  state.lock.withLock {
    if state.listed.isEmpty { state.listed = state.windowList() }
    state.subscribers.append((session, session, state.listGeneration, false))
  }
  state.flusher.register(session) {
    let news = state.lock.withLock { () -> [RadharcIPC.WindowInfo]? in
      guard let i = state.subscribers.firstIndex(where: { $0.key == session }),
        state.subscribers[i].asked, state.subscribers[i].sent != state.listGeneration
      else { return nil }
      state.subscribers[i].asked = false
      state.subscribers[i].sent = state.listGeneration
      return state.listed
    }
    guard let news, let connection = IPCService.current?.connection(for: session) else { return }
    try? RadharcIPC.WindowsEventSender.sendChanged(WindowsSession.visible(state, news, client: client, manage: manage), on: connection)
  }
}

// MARK: The router

/// One endpoint, several protocols: the node a session is bound to says which.
struct RadharcRouter: IPCServing, ~Copyable {
  var connection = IPCServerConnection()
  var tree: NodeIPC.NodeServer<TreeServer>
  var compositor: RadharcIPC.CompositorServer<CompositorSession>
  var window: RadharcIPC.WindowServer<WindowSession>
  var windows: RadharcIPC.WindowsServer<WindowsSession>
  var capture: RadharcIPC.CaptureServer<CaptureSession>
  let state: State

  init(state: State, tree: Tree) {
    self.state = state
    self.tree = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
    self.tree.connection.deferral = tree.deferral
    compositor = RadharcIPC.CompositorServer(impl: CompositorSession(state: state))
    window = RadharcIPC.WindowServer(impl: WindowSession(state: state))
    windows = RadharcIPC.WindowsServer(impl: WindowsSession(state: state))
    capture = RadharcIPC.CaptureServer(impl: CaptureSession(state: state))
  }

  mutating func handle(_ message: IPCMessage, token: consuming ReplyToken, region: IPCRegion) throws(IPCError<Never>) {
    switch state.route(ipcCurrent.node)?.route ?? .tree {
    case .compositor: try compositor.handle(message, token: token, region: region)
    case .window: try window.handle(message, token: token, region: region)
    case .windows: try windows.handle(message, token: token, region: region)
    case .capture: try capture.handle(message, token: token, region: region)
    default: try tree.handle(message, token: token, region: region)
    }
  }
}

/// A session of the window at `node` ended: whether it was the last.
func windowDetached(_ state: State, node: UInt64) -> Bool {
  state.lock.withLock {
    guard let ws = state.windows.first(where: { $0.node == node }) else { return false }
    ws.sessions -= 1
    return ws.sessions <= 0
  }
}
