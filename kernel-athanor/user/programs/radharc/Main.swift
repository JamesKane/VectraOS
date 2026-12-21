// [BM] Radharc on Athanor: the compositor. Paints the desk on the boot framebuffer (a window of the root lease) and serves its tree.
import IPC
import Node
import Radharc
import PCI
import Sys

/// The latch thread: at the vblank after each change.
func runLatch(_ state: State) {
  var seen: Int64 = 0
  var latched: Int64 = 0
  while true {
    let now = Clock.monotonic()
    let due = state.lock.withLock { () -> Int64? in
      state.tick(now)
      return state.due(at: state.clock.at(state.clock.after(now) + 1))
    }
    if due != 0 {
      _ = try? state.work.wait(until: seen + 1, deadline: due ?? 0)
      seen = state.work.read()
      let again = state.lock.withLock { () -> Int64? in
        let woke = Clock.monotonic()
        state.tick(woke)
        return state.due(at: woke + state.period)
      }
      if again != 0 { continue }
    } else {
      seen = state.work.read()
    }
    let vblank = state.lock.withLock { () -> Int64 in
      var n = max(state.clock.after(Clock.monotonic() + state.latchLead), latched + 1)
      if Clock.monotonic() > state.clock.at(n) - state.latchLead { n += 1 }
      latched = n
      return state.clock.at(n)
    }
    sleep(until: vblank - state.latchLead)
    let woke = Clock.monotonic()
    state.lock.withLock { state.latch(vblank: vblank, now: woke) }
  }
}

func radharcMain(_ started: Startup) throws(Status) {
  // The launcher hands it the boot framebuffer and the virtio input functions (pci(3)); it holds no lease.
  guard let granted = Framebuffer.granted(started) else { throw Status.invalid }
  let fb = granted.framebuffer
  let at = try Framebuffer.map(fb, granted.window)
  let inputBus = try? PCIBus(granted: started)
  let out = unsafe FramebufferOut(UnsafeMutableRawPointer(bitPattern: UInt(at))!, stride: Int(fb.stride), swap: fb.bgr)
  let state = State(width: Int(fb.width), height: Int(fb.height), framebuffer: out, work: try Counter.create())
  state.lock.withLock {
    state.refreshOutputs()
    state.clock.mode(refresh: 0, now: Clock.monotonic())
  }
  let tree = Tree()
  state.tree = tree
  if let image = started.take(HandleType.bootfs), let boot = try? Bootfs.map(image.release(), me: Process.own) {
    let faces = bootFaces(boot)
    Log.write("athanor: radharc: \(faces.count) faces\n")
    let themes = ThemeTree(state: state, control: ThemeControl(preferred: "platinum-indigo", installed: boot.files(prefix: "lib/theme/").map { (String(decoding: Array($0.name.utf8.dropFirst(10)), as: UTF8.self), boot.bytes(offset: $0.offset, length: $0.length)) }))
    state.lock.withLock { state.faces = faces; state.desk.themes = themes }
    themes.publish()
  }
  _ = try Thread.spawn { runLatch(state) }
  _ = try Thread.spawn { state.flusher.run() }
  _ = try Thread.spawn { state.runLater() }
  state.lock.withLock { state.wake() }
  // The first frame: the desk's colour shows at the corner.
  var tries = 0
  while state.lock.withLock({ state.latches }) == 0 {
    sleep(until: Clock.monotonic() + 5_000_000)
    tries += 1
    if tries > 2000 { Process.fail("no first frame") }
  }
  let pixel = state.lock.withLock { state.framebuffer.shown(x: 4, y: 4) } ?? 0
  Log.write("athanor: radharc: painted \(String(pixel, radix: 16)) on \(fb.width)x\(fb.height)\n")
  if started.args.count > 1, started.args[1] == "once" { Process.exit(code: pixel == 0 ? 3 : 0) }
  guard let endpoint = started.take(HandleType.user0) else { throw Status.invalid }
  let ns = Namespace(started)
  // The client's tree: one, for the program the launcher starts beside it, with every grant the desktop-test uses.
  let view = tree.makeView()
  let grants = ["prompt", "chooser", "layout", "shortcuts", "capture", "clipboard", "lock", "shell", "manage"]
  guard let kit = try? KeyboardKit() else { throw Status.noMemory }
  state.kit = kit
  let inputs = startInput(state, kit, inputBus)
  _ = try Thread.spawn { runRepeat(state, kit) }
  // Settings: workspaces, the lock and the scale as kept, the theme Settings hold, the desk worker, the keyboard's repeat and layout, the grants followed.
  state.desk.ns = ns
  state.lock.withLock {
    restoreWorkspaces(state, ns)
    restoreLock(state, ns)
  }
  settleScale(state, ns)
  state.lock.withLock {
    state.desk.themedSpace = state.scene.current
    state.desk.ask(.theme)
  }
  _ = try Thread.spawn { runDesk(state, ns) }
  kit.apply(state, ns)
  _ = try Thread.spawn { followGrants(state, ns, kit) }
  populate(state, view, client: "desktop-test", grants: grants, inputs: inputs,
           display: "framebuffer \(fb.width)x\(fb.height) stride \(fb.stride)", admitted: "none")
  let service = IPCService(endpoint: endpoint, rootNode: view.base.id)
  ipcOnAttach = { session, node in
    switch state.route(node)?.route ?? .tree {
    case .window: windowAttached(state, session: session, node: node)
    case .windows: windowsAttached(state, session: session, node: node)
    case .capture: if let r = state.route(node) { captureAttached(state, session: session, client: r.client, ns) }
    default: tree.sessionAttached(session, node: node)
    }
  }
  ipcOnGone = { session, node in
    switch state.route(node)?.route ?? .tree {
    case .window:
      if let id = state.route(node)?.window, session != 0, windowDetached(state, node: node) { closeWindow(state, id) }
    case .windows: if session != 0 { state.lock.withLock { state.subscribers.removeAll { $0.key == session } }; state.flusher.drop(session) }
    case .capture: if session != 0 { captureEnded(state, session: session) }
    default: if session != 0 { tree.sessionEnded(session, node: node) }
    }
  }
  var router = RadharcRouter(state: state, tree: tree)
  ipcAfterServe = { tree.commitWaits() }
  Log.write("athanor: radharc: serving\n")
  try service.serve(&router)
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do {
    let started = try Startup.run(at: startup)
    try radharcMain(started)
  } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
  Process.exit(code: 0)
}
