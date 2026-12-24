// SPDX-License-Identifier: BSD-3-Clause

// bin/deskbar (deskbar(4), D114): Deskbar, a panel
// at the screen's top right sized to what it shows. It wakes only when
// something it shows changes: each of its threads waits in one read or
// event, for Radharc's window list (`windows`: each change, then its
// entries), whether someone is at the desktop (`/svc/windows/idle`), the
// gauges (the processor's load and the memory in use from the kernel's support page, and the GPU driver's `load`, read once a second
// on a timed wait while someone is at the desktop),
// and Deskbar's settings (a watch on /data/Settings). The launcher's apps
// are read again with each change of the list (/svc/launcher/apps) and
// started through its `ctl`; a window is raised, hidden, shown or closed
// through `windows`. Radharc draws the clock in the place the panel leaves
// for it, so no thread here wakes for the time.
//
// Its tree's `status` says what it shows, for its boot test: `ready`,
// `screen W H`, `panel X Y W H` (where its window is, in the screen's
// pixels), `clock X Y W H`, `apps N` (the launcher's), `menu N` (those its
// menu lists: not a `test` app, manifest(6)), `menu open X Y W H` while
// its menu is, in the screen's pixels, `running NAME N` an app, and `icon NAME own` or `cube` after it,
// `button X Y W H VectraOS`, the menu's name, `item X Y W H LABEL` for each row of an open menu,
// `desktop idle` or `active`, the gauges'
// readings, `wakeups N`, its loop's, and `sampler reading` or `parked`, the gauges' thread. With DESKBAR_TEST in its environment it logs each change.

import DeskbarApp
import IPC
import Kit
import KitPlatform
import Node
import Radharc
import Settings
import Sys
import UICore
import VX

func fail(_ what: String) -> Never {
  print("deskbar: FAILED: \(what)")
  Process.exit(code: 1)
}

/// What the threads bring the main thread.
final class Inbox: Sendable {
  let list = Locked<[WindowItem]?>(nil)
  let spaces = Locked<[WorkspaceItem]?>(nil)
  let cpu = Locked<String?>(nil)
  let gpu = Locked<String?>(nil)
  let memory = Locked<String?>(nil)
  let idle = Locked<Bool?>(nil)
  let capturing = Locked<[String]?>(nil)
  let settings = Locked(false)
  /// Whether the gauges' thread takes readings; else it waits for someone to come.
  let sampling = Locked(false)
  /// What `status` says, made by the main thread.
  let status = Locked("")
}

/// How long a thread waits before it tries again what the machine had no room for.
let again: Int64 = 1_000_000_000

/// Reads a file answered on change (D114) for good on a thread of its own,
/// giving each answer to `body`; ends when the file does. A file that can't be
/// read for now, the machine having run out of something, is read again after a while.
func follow(_ ns: Namespace, _ path: String, _ body: @escaping @Sendable (String) -> Void) {
  _ = try? Thread.spawn {
    while true {
      do throws(NamespaceError) {
        var file = try ns.open(path)
        while true {
          let bytes: [UInt8]
          do throws(NodeIPC.NodeClient.Failure) { bytes = try file.read(offset: 0, max: 256) } catch { throw NamespaceError(error) }
          if bytes.isEmpty { return }
          body(String(decoding: bytes, as: UTF8.self))
        }
      } catch {
        guard case .transport(let status) = error, status != .revoked else { return }
        sleep(until: Clock.monotonic() + again)
      }
    }
  }.release()
}

/// Each second, the shares of the last second the processor's cores ran threads (the support page's busy times) and the GPU had jobs in
/// flight (two readings of the driver's `load`, `/mnt/devmgr/dev/gpu0/load`), and the memory in use (the support page's frames). A thread
/// of its own waits on a bell for the first second after someone comes and for each second after, and without a wait to end for none
/// while nobody is at the desktop or the gauges are off, so it wakes nothing then.
final class Sampler: @unchecked Sendable {
  let ns: Namespace
  let deliver: @Sendable (_ cpu: String?, _ gpu: String?, _ memory: String) -> Void
  let lock = Lock()
  let bell: Counter
  var active = false
  var on = true

  init?(_ ns: Namespace, _ inbox: Inbox, deliver: @escaping @Sendable (String?, String?, String) -> Void) {
    guard let b = try? Counter.create() else { return nil }
    self.ns = ns
    self.deliver = deliver
    bell = b
    _ = try? Thread.spawn { [self] in
      var seen = bell.read()
      var last: (busy: Int64, at: Int64)?
      var ran: (busy: UInt64, at: Int64)?
      while true {
        let running = lock.withLock { active && on }
        inbox.sampling.withLock { $0 = running }
        if !running {
          last = nil
          ran = nil
          try? bell.wait(until: seen + 1)
        } else {
          let now = Gauges.load(ns.readText("/mnt/devmgr/dev/gpu0/load") ?? "")
          var share: String?
          if let now, let was = last, let p = Gauges.share(from: was, to: now) { share = "busy \(p)\n" }
          last = now
          let busy = Load.busyTotal(), at = Clock.monotonic()
          var cpu: String?
          if let was = ran { cpu = "busy \(Load.share(busy: busy &- was.busy, over: at - was.at, cores: Load.cores))\n" }
          ran = (busy, at)
          let f = Load.frames
          deliver(cpu, share, "total \(f.total * 4096)\nfree \(f.free * 4096)\n")
          try? bell.wait(until: seen + 1, deadline: Clock.monotonic() + 1_000_000_000)
        }
        seen = bell.read()
      }
    }.release()
  }

  func set(active a: Bool? = nil, on o: Bool? = nil) {
    lock.withLock {
      if let a { active = a }
      if let o { on = o }
    }
    try? bell.add(1)
  }
}

final class NativeHost: DeskbarHost {
  let ns: Namespace
  let session: Session
  let bar: Deskbar
  let testing: Bool
  let inbox = Inbox()
  var windows: RadharcIPC.WindowsClient?
  var panel: KitWindow?
  var sampler: Sampler?
  /// Deskbar's settings: the clock's hours, the gauges.
  var clock24 = true
  var showGauges = true
  var cpuText = "", gpuText = "", memoryText = ""
  var idle = false
  var clockAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  /// The screen, and the panel's place on it.
  var screen = (width: Int32(1280), height: Int32(800))
  var panelAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  /// The open menu's rectangle, in the screen's pixels.
  var menuAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  var ready = false
  var said = ""
  /// The icon files already said to be wrong.
  var badIcons: [String] = []

  init(ns: Namespace, session: Session, testing: Bool) {
    self.ns = ns
    self.session = session
    self.testing = testing
    bar = Deskbar(host: nil)
    bar.host = self
  }

  func say(_ line: String) { if testing { print("deskbar: " + line) } }

  func start(_ service: String) {
    guard var ctl = try? ns.open("/svc/launcher/ctl"), (try? ctl.writeText("start \(service)")) != nil else {
      say("start \(service): refused")
      return
    }
    Recent.note(Recent.apps, service, ns)
    say("started \(service)")
  }

  /// Tracker's Find: a query window, through the plumber (its `find`).
  func find() {
    let routed = (try? session.route(Route(type: "tracker/find", data: "find"))) != nil
    say(routed ? "find" : "find: nothing listens")
  }

  /// A recent item opened: a document routed by its type, a folder to
  /// Tracker (the plumber's folder rule), an app started.
  func open(recent item: String, kind: RecentKind) {
    switch kind {
    case .apps:
      start(item)
    case .folders:
      _ = try? session.route(Route(wdir: item, type: "text", data: item))
    case .documents:
      let f = item.split(separator: "\t", maxSplits: 1).map(String.init)
      guard f.count == 2 else { return }
      let folder = f[1].split(separator: "/").dropLast().joined(separator: "/")
      _ = try? session.route(Route(wdir: "/" + folder, type: f[0], data: f[1]))
    }
    say("recent \(kind.rawValue) \(item)")
  }

  func top(_ window: UInt32) { _ = try? windows?.top(id: window) }
  func hide(_ window: UInt32) { _ = try? windows?.hide(id: window) }
  func show(_ window: UInt32) { _ = try? windows?.show(id: window) }
  func close(_ window: UInt32) { _ = try? windows?.close(id: window) }
  func workspace(_ n: Int) { _ = try? windows?.workspace(UInt32(n)) }

  /// Locks the screen (D118): Radharc refuses if nothing could unlock it.
  func lock() {
    guard var ctl = try? ns.open("/svc/windows/ctl"), (try? ctl.writeText("lock")) != nil else {
      say("lock: refused")
      return
    }
    say("lock")
  }

  /// Restarts or powers off the machine: `reboot` or `poweroff` to the
  /// launcher's `machine` tree, which tells the services first.
  func restart() { power("reboot") }
  func powerOff() { power("poweroff") }
  /// Its `ctl`, held open since the start: a machine with no room for one more session can still be restarted.
  var machine: NodeIPC.NodeClient?
  func openMachine() -> NodeIPC.NodeClient? {
    guard var ctl = try? ns.open("/svc/machine/ctl"), (try? ctl.stat(fields: 0)) != nil else { return nil }
    return ctl
  }
  func power(_ command: String) {
    if machine == nil { machine = openMachine() }
    guard (try? machine?.writeText(command)) != nil else {
      Log.error("deskbar: \(command): the launcher didn't take it")
      say("\(command): refused")
      return
    }
    say(command)
  }

  /// The drawer, notices' (D117), where the image has notices.
  func drawer() {
    guard var ctl = try? ns.open("/svc/notices/ctl"), (try? ctl.writeText("drawer")) != nil else {
      say("drawer: no notices")
      return
    }
    say("drawer")
  }

  /// The last read of the apps failed.
  var appsFailed = false

  func readApps() {
    let text: String
    do throws(NamespaceError) {
      var f = try ns.open("/svc/launcher/apps")
      do throws(NodeIPC.NodeClient.Failure) { text = try f.readText() } catch { throw NamespaceError(error) }
    } catch {
      // The apps read last stay. (Said once, until a read is answered.)
      if !appsFailed { Log.error("deskbar: can't read /svc/launcher/apps: " + error.text) }
      appsFailed = true
      return
    }
    appsFailed = false
    bar.apps = AppEntry.parse(text)
    readIcons()
  }

  /// Each app's icon file, read again with the list (an app installed since, or whose file changed): one that
  /// can't be read or isn't an icon leaves the app its cube, and is said once in a test.
  func readIcons() {
    var wanted: [String] = []
    for a in bar.apps where !a.icon.isEmpty && !wanted.contains(a.icon) { wanted.append(a.icon) }
    for path in wanted {
      var shape: IconShape?
      var why = "", read = false
      if var f = try? ns.open(path), let bytes = try? f.readAll() {
        read = true
        shape = try? IconShape(file: bytes)
        why = "not an icon file"
      } else {
        why = "can't read it"
      }
      if shape == nil, !badIcons.contains(path) {
        badIcons.append(path)
        say("icon \(path): \(why)")
      }
      // (One that can't be read now keeps the icon it had.)
      if shape != nil || read { bar.setIcon(path, shape) }
    }
    for old in bar.icons.map { $0.path } where !wanted.contains(old) { bar.setIcon(old, nil) }
  }

  func readSettings() {
    clock24 = Settings.value(Settings.clock24, ns).bool ?? true
    showGauges = Settings.value(Settings.gauges, ns).bool ?? true

    sampler?.set(on: showGauges)
    clockAt = nil  // given to Radharc again, with its hours
    say("settings clock \(clock24 ? 24 : 12) gauges \(showGauges ? "on" : "off")")
  }

  /// The Recent lists, read when the menu opens.
  var recentRead = false
  func readRecent() {
    bar.recent = [.documents: Recent.list(Recent.documents, ns), .folders: Recent.list(Recent.folders, ns),
                  .apps: Recent.list(Recent.apps, ns)]
  }

  static func items(_ spaces: [RadharcIPC.WorkspaceInfo]) -> [WorkspaceItem] {
    spaces.map { WorkspaceItem(number: Int($0.number), tiled: $0.mode == .tile, current: $0.current) }
  }

  static func items(_ entries: [RadharcIPC.WindowEntry], hidden: [UInt32]) -> [WindowItem] {
    entries.map {
      WindowItem(id: $0.id, title: $0.title, app: $0.app, focused: $0.focused, furniture: $0.desktop || $0.panel,
                 desktop: $0.desktop, hidden: hidden.contains($0.id))
    }
  }

  /// Before each frame: what the threads brought.
  func refresh() {
    if bar.open == .apps {
      // The apps again as the menu opens: one installed since the desk came
      // up (launcher(8)) is in it.
      if !recentRead {
        readRecent()
        readApps()
      }
      recentRead = true
    } else if bar.open == nil {
      recentRead = false
    }
    if let l = inbox.list.withLock({ l in defer { l = nil }; return l }) {
      bar.update(l)
      readApps()
    }
    if let s = inbox.spaces.withLock({ s in defer { s = nil }; return s }) { bar.workspaces = s }
    if inbox.settings.withLock({ c in defer { c = false }; return c }) { readSettings() }
    if let t = inbox.cpu.withLock({ t in defer { t = nil }; return t }) { cpuText = t }
    if let t = inbox.gpu.withLock({ t in defer { t = nil }; return t }) { gpuText = t }
    if let t = inbox.memory.withLock({ t in defer { t = nil }; return t }) { memoryText = t }
    if let i = inbox.idle.withLock({ i in defer { i = nil }; return i }) { idle = i }
    if let c = inbox.capturing.withLock({ c in defer { c = nil }; return c }) { bar.capturing = c }
    bar.gauges = showGauges ? [Gauges.cpu(cpuText), Gauges.gpu(gpuText), Gauges.memory(memoryText)] : []
    report()
  }

  /// `status`, and in a test each line that changed.
  func report() {
    var lines: [String] = []
    if ready { lines.append("ready") }
    if let c = clockAt { lines.append("clock \(c.x) \(c.y) \(c.width) \(c.height) \(clock24 ? 24 : 12)") }
    lines.append("screen \(screen.width) \(screen.height)")
    if let p = panelAt { lines.append("panel \(p.x) \(p.y) \(p.width) \(p.height)") }
    lines.append("apps \(bar.apps.count)")
    lines.append("menu \(bar.ordinaryApps.count + bar.preferenceApps.count)")
    if let m = menuAt { lines.append("menu open \(m.x) \(m.y) \(m.width) \(m.height)") }
    if !bar.workspaces.isEmpty {
      lines.append("workspaces " + bar.workspaces.map { ($0.tiled ? "T" : "S") + ($0.current ? "*" : "") }.joined(separator: " "))
    }
    for a in bar.running {
      lines.append("running \(a.name) \(a.windows.count)")
      lines.append("icon \(a.name) " + (bar.hasIcon(forApp: a.name) ? "own" : "cube"))
    }
    lines.append("desktop " + (idle ? "idle" : "active"))
    if !bar.capturing.isEmpty { lines.append("capturing " + bar.capturing.joined(separator: " ")) }
    lines.append("gauges " + (showGauges ? "on" : "off"))
    for g in bar.gauges { lines.append("gauge \(g.name) \(g.reading)") }
    rows(&lines)
    let text = lines.joined(separator: "\n") + "\n"
    if testing, text != said {
      let before = said.split(separator: "\n")
      for l in text.split(separator: "\n") where !before.contains(l) { say(String(l)) }
    }
    said = text
    let wakeups = session.wakeups
    inbox.status.withLock { $0 = text + "wakeups \(wakeups)\n" }
  }

  /// Where the menu's name is, and each row of an open menu, on the screen: from the last frame's layout.
  func rows(_ lines: inout [String]) {
    guard let w = panel, let p = panelAt else { return }
    let k = Float(w.configuration?.scale ?? 120) / 120
    for n in w.runner.ui.access where n.width > 0 && n.height > 0 {
      let name = n.role == .menu && n.label == "VectraOS"
      guard name || (bar.open != nil && n.role == .menuItem) else { continue }
      let x = p.x + Int32((n.x * k).rounded()), y = p.y + Int32((n.y * k).rounded())
      let width = Int32((n.width * k).rounded()), height = Int32((n.height * k).rounded())
      lines.append((name ? "button" : "item") + " \(x) \(y) \(width) \(height) " + n.label)
    }
  }

  /// After a frame: the panel sized to what it shows, and the clock's
  /// place given to Radharc.
  func fit(_ w: KitWindow) {
    guard w === panel else { return }
    let h = Int32(bar.height(w.runner.ui.painter).rounded(.up))
    // The window list and the screen are in device pixels; the panel is laid out in logical ones (D203).
    let k = Float(w.configuration?.scale ?? 120) / 120
    if Int32(w.runner.ui.height) != h, let me = try? windows?.entries().first(where: { $0.app == "Deskbar" && $0.panel }) {
      _ = try? windows?.resize(id: me.id, width: UInt32((Theme.cqw(15) * k).rounded()), height: UInt32((Float(h) * k).rounded()))
    }
    // Where the panel is, for its menu's room, and where the menu is.
    if let me = try? windows?.entries().first(where: { $0.app == "Deskbar" && $0.panel }) {
      let a = me.area
      panelAt = (Int32(a.x), Int32(a.y), Int32(a.width), Int32(a.height))
      bar.place = (Float(a.x) / k, Float(a.y) / k, Float(a.width) / k, Float(a.height) / k, Float(screen.width) / k,
                   Float(screen.height) / k)
    }
    var menu: (x: Int32, y: Int32, width: Int32, height: Int32)?
    if let p = panelAt, bar.open != nil,
      let n = w.runner.ui.access.first(where: { $0.role == .menu && $0.label != "VectraOS" }), n.width > 0
    {
      menu = (p.x + Int32((n.x * k).rounded()), p.y + Int32((n.y * k).rounded()), Int32((n.width * k).rounded()),
              Int32((n.height * k).rounded()))
    }
    menuAt = menu
    if let n = w.runner.ui.access.first(where: { $0.label == "Clock" }) {
      let at = (x: Int32(n.x.rounded()), y: Int32(n.y.rounded()), width: Int32(n.width.rounded()),
                height: Int32(n.height.rounded()))
      if clockAt.map({ $0 != at }) ?? true {
        clockAt = at
        session.showClock(w, x: at.x, y: at.y, width: at.width, height: at.height, hours24: clock24)
      }
    }
    ready = true
    report()
  }

  func run() throws {
    guard let cch = try? ns.connect("/svc/windows/compositor"), let wch = try? ns.connect("/svc/windows/windows"),
      let feed = try? ns.connect("/svc/windows/windows")
    else { throw Status.badHandle }
    var compositor = RadharcIPC.CompositorClient(channel: cch)
    if let info = try? compositor.screen() { screen = (Int32(info.width), Int32(info.height)) }
    windows = RadharcIPC.WindowsClient(channel: wch)
    machine = openMachine()
    readApps()
    // Flush in the corner (Fitts's law: a corner is the easiest place to hit).
    let width = Int32(Theme.cqw(15))
    let corner = Deskbar.corner(screenWidth: screen.width, width: width)
    bar.place = (Float(corner.x), Float(corner.y), Float(width), 80, Float(screen.width), Float(screen.height))
    panel = try session.open(bar, width: width, height: 80, at: Deskbar.corner(screenWidth: screen.width, width: width),
                             panel: true)
    let wake = session.waker, inbox = self.inbox
    // The window list, as it changes.
    let feedRaw = feed.release()
    _ = try Thread.spawn {
      var w = RadharcIPC.WindowsClient(channel: Handle(raw: feedRaw))
      // Asked before the list is read, and again before each reading, so no change is missed.
      while true {
        do throws(IPCError<Never>) {
          try w.watch()
          let e = try w.entries()
          let hidden = (try? w.hidden()) ?? []
          inbox.list.withLock { $0 = NativeHost.items(e, hidden: hidden) }
          if let s = try? w.workspaces() { inbox.spaces.withLock { $0 = NativeHost.items(s) } }
          wake()
        } catch {
          guard case .transport(let status) = error, status != .revoked else { return }
          // The machine has run out of something: asked again after a while.
          sleep(until: Clock.monotonic() + again)
          continue
        }
        while true {
          guard let event = try? w.nextEvent() else { return }
          if case .changed = event { break }
        }
      }
    }.release()
    // The gauges, while someone is at the desktop: the CPU's, and the GPU's share and the memory in use, sampled once a second.
    let sampler = Sampler(ns, inbox) { cpu, gpu, memory in
      if let cpu { inbox.cpu.withLock { $0 = cpu } }
      if let gpu { inbox.gpu.withLock { $0 = gpu } }
      inbox.memory.withLock { $0 = memory }
      wake()
    }
    self.sampler = sampler
    follow(ns, "/svc/windows/idle") { text in
      let idle = text.hasPrefix("idle")

      sampler?.set(active: !idle)
      inbox.idle.withLock { $0 = idle }
      wake()
    }
    // Who holds `capture`, as it changes: the lamp (D175).
    follow(ns, "/svc/windows/capturing") { text in
      inbox.capturing.withLock { $0 = Deskbar.holders(text) }
      wake()
    }
    // Deskbar's settings, at start and as they change: read once the watch is made, so that no change falls between.
    let watched = Settings.watch(ns)
    readSettings()
    if let watch = watched {
      let raw = watch.takeConnection().takeChannel().release()
      _ = try Thread.spawn {
        var w = NodeIPC.NodeClient(channel: Handle(raw: raw))
        while let e = try? w.nextEvent() {
          guard case .changed(let c) = e, Settings.touches(c, "Deskbar") else { continue }
          inbox.settings.withLock { $0 = true }
          wake()
        }
      }.release()
    }
  }
}

@main struct DeskbarMain {
  static func main() {
    let start = Startup.current
    guard let ns = processNamespace() else { fail("no namespace") }
    guard let session = try? Session() else { fail("no session") }
    session.appName = "Deskbar"
    let host = NativeHost(ns: ns, session: session, testing: ns.getenv("DESKBAR_TEST") != nil)
    // Its tree: `status`, for its test and for rc.
    if let export = start.export(), let dispatcher = try? IPCDispatcher() {
      let tree = NodeTree(dispatcher: dispatcher)
      let inbox = host.inbox
      tree.text("status", read: {
        inbox.status.withLock { $0 } + (inbox.sampling.withLock { $0 } ? "sampler reading\n" : "sampler parked\n")
      })
      if (try? tree.serve(export)) != nil { _ = try? Thread.spawn { dispatcher.run() }.release() }
    }
    if host.testing { session.popupTrace = { host.say("popup: " + $0) } }
    session.beforeFrame = { _ in host.refresh() }
    // (A wake that draws nothing still counts in `status`.)
    session.onWake = { host.report() }
    session.afterFrame = { w in
      host.fit(w)
      return false
    }
    guard (try? host.run()) != nil else { fail("can't start") }
    session.run()
    print("deskbar: ended")
    Process.exit(code: 0)
  }
}
