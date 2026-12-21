// SPDX-License-Identifier: BSD-3-Clause

// deskbar: the panel at the screen's top right (deskbar(4)), a Kit app over KitPlatform: the apps the launcher can start (its `apps`, started
// with `ctl start`), the windows Radharc has (the `windows` leaf, as it changes) grouped by app, and the clock Radharc draws where the panel
// leaves room, the Recent lists (/data/Settings/Recent, read when the menu opens), Find (routed to the plumber), the drawer (notices' `ctl`),
// the capture lamp (Radharc's `capturing`, as it changes) and its settings (the clock's hours). No gauges: the machine serves no /proc yet.

import DeskbarApp
import IPC
import Kit
import KitPlatform
import Node
import Radharc
import Settings
import Sys

final class Host: DeskbarHost {
  let ns: Namespace
  var windows: RadharcIPC.WindowsClient?
  var session: Session?
  init(ns: Namespace) { self.ns = ns }

  func start(_ service: String) {
    guard var ctl = try? ns.open("/svc/launcher/ctl"), (try? ctl.writeText("start \(service)")) != nil else {
      Log.write("athanor: deskbar: start \(service): refused\n")
      return
    }
    Recent.note(Recent.apps, service, ns)
    Log.write("athanor: deskbar: started \(service)\n")
  }
  func top(_ window: UInt32) { try? windows?.top(id: window) }
  func hide(_ window: UInt32) { try? windows?.hide(id: window) }
  func show(_ window: UInt32) { try? windows?.show(id: window) }
  func close(_ window: UInt32) { try? windows?.close(id: window) }
  /// A message to the plumber, which picks the port by its rules.
  func route(wdir: String, type: String, data: String) -> Bool {
    let text = "deskbar\n\n\(wdir)\n\(type)\n\n\(data.utf8.count)\n\(data)"
    return ns.writeText("/svc/plumber/send", text)
  }
  /// Tracker's Find: a query window, through the plumber (its `tracker/find` rule).
  func find() {
    let routed = route(wdir: "/", type: "tracker/find", data: "find")
    Log.write(routed ? "athanor: deskbar: find\n" : "athanor: deskbar: find: nothing listens\n")
  }
  /// A recent item opened: a document routed by its type, a folder by the plumber's folder rule, an app started.
  func open(recent item: String, kind: RecentKind) {
    switch kind {
    case .apps:
      start(item)
    case .folders:
      _ = route(wdir: item, type: "text", data: item)
    case .documents:
      let f = item.split(separator: "\t", maxSplits: 1).map(String.init)
      guard f.count == 2 else { return }
      let folder = f[1].split(separator: "/").dropLast().joined(separator: "/")
      _ = route(wdir: "/" + folder, type: f[0], data: f[1])
    }
    Log.write("athanor: deskbar: recent \(kind.rawValue) \(item)\n")
  }
  func workspace(_ n: Int) { try? windows?.workspace(UInt32(n)) }
  /// The drawer, notices': its `ctl`, where the image has notices.
  func drawer() {
    guard var ctl = try? ns.open("/svc/notices/ctl"), (try? ctl.writeText("drawer")) != nil else {
      Log.write("athanor: deskbar: drawer: no notices\n")
      return
    }
    Log.write("athanor: deskbar: drawer\n")
  }
  func lock() {
    guard var ctl = try? ns.open("/svc/windows/ctl") else { return }
    _ = try? ctl.writeText("lock")
  }
  func restart() { power("reboot") }
  func powerOff() { power("off") }
  func power(_ verb: String) {
    guard var ctl = try? ns.open("/svc/launcher/ctl") else { return }
    _ = try? ctl.writeText(verb)
  }
}

func items(_ entries: [RadharcIPC.WindowEntry], hidden: [UInt32]) -> [WindowItem] {
  var out: [WindowItem] = []
  for e in entries {
    out.append(WindowItem(id: e.id, title: e.title, app: e.app, focused: e.focused, furniture: e.desktop || e.panel, desktop: e.desktop,
                          hidden: hidden.contains(e.id)))
  }
  return out
}

func workspaceItems(_ spaces: [RadharcIPC.WorkspaceInfo]) -> [WorkspaceItem] {
  var out: [WorkspaceItem] = []
  for s in spaces { out.append(WorkspaceItem(number: Int(s.number), tiled: s.mode == .tile, current: s.current)) }
  return out
}

func windowsClient(_ ns: Namespace) -> RadharcIPC.WindowsClient? {
  guard let cap = try? ns.connect("/svc/windows/windows"), let session = try? IPCSession.attach(to: cap) else { return nil }
  return RadharcIPC.WindowsClient(session: session)
}

/// The Recent lists, as Settings keeps them.
func recentLists(_ ns: Namespace) -> [RecentKind: [String]] {
  [.documents: Recent.list(Recent.documents, ns), .folders: Recent.list(Recent.folders, ns), .apps: Recent.list(Recent.apps, ns)]
}

func run(_ startup: UInt64) throws -> UInt64 {
  let started = try Startup.run(at: startup)
  let status = StatusText()
  try serveStatus(started, status)
  let ns = Namespace()
  var i = 0
  while i < started.names.count {
    if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try ns.mount(h, at: started.names[i]) }
    i += 1
  }
  let session = try Session()
  session.appName = "Deskbar"
  let host = Host(ns: ns)
  host.session = session
  let bar = Deskbar(host: host)
  host.windows = windowsClient(ns)
  var screen = (width: Int32(1280), height: Int32(800))
  if let cap = try? ns.connect("/svc/windows/compositor"), let s = try? IPCSession.attach(to: cap) {
    var compositor = RadharcIPC.CompositorClient(session: s)
    if let info = try? compositor.screen() { screen = (Int32(info.width), Int32(info.height)) }
  }
  func readApps() {
    bar.apps = AppEntry.parse(ns.readText("/svc/launcher/apps") ?? "")
  }
  readApps()
  var clock24 = Settings.value(Settings.clock24, ns).bool ?? true
  bar.recent = recentLists(ns)
  Log.write("athanor: deskbar: recent \(bar.recent[.documents]?.count ?? 0) documents, \(bar.recent[.folders]?.count ?? 0) folders, \(bar.recent[.apps]?.count ?? 0) apps, clock \(clock24 ? 24 : 12)\n")
  var clockAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  let width = Int32(Theme.cqw(15))
  let corner = Deskbar.corner(screenWidth: screen.width, width: width)
  bar.place = (Float(corner.x), Float(corner.y), Float(width), 80, Float(screen.width), Float(screen.height))
  let panel = try session.open(ns, bar, width: width, height: 80, at: corner, panel: true)
  // The window list, as it changes.
  let wake = session.waker
  if var feed = windowsClient(ns) {
    _ = try Thread.spawn {
      try? feed.watch()
      if let e = try? feed.entries() {
        let hidden = (try? feed.hidden()) ?? []
        session.deliver { bar.update(items(e, hidden: hidden)); readApps() }
      }
      if let s = try? feed.workspaces() { session.deliver { bar.workspaces = workspaceItems(s) } }
      wake()
      while let event = try? feed.nextEvent() {
        guard case .changed = event else { continue }
        try? feed.watch()
        guard let e = try? feed.entries() else { continue }
        let hidden = (try? feed.hidden()) ?? []
        session.deliver { bar.update(items(e, hidden: hidden)); readApps() }
        if let s = try? feed.workspaces() { session.deliver { bar.workspaces = workspaceItems(s) } }
        wake()
      }
    }.release()
  }
  // Who holds `capture`, as it changes: the lamp.
  if var f = try? ns.open("/svc/windows/capturing") {
    _ = try Thread.spawn {
      while let bytes = try? f.read(offset: 0, max: 256), !bytes.isEmpty {
        let holders = Deskbar.holders(String(decoding: bytes, as: UTF8.self))
        session.deliver {
          bar.capturing = holders
          Log.write("athanor: deskbar: lamp \(holders.isEmpty ? "dark" : holders.joined(separator: " "))\n")
        }
      }
    }.release()
  }
  // The gauges, once a second: the processor's load over the last second (the cores' busy times from the support page, no call) and the
  // memory in use. The first reading is logged.
  _ = try Thread.spawn {
    var was = Load.busyTotal()
    var wasAt = Clock.monotonic()
    var logged = false
    while true {
      sleep(until: wasAt + 1_000_000_000)
      let busy = Load.busyTotal(), at = Clock.monotonic()
      let cpu = Load.share(busy: busy &- was, over: at - wasAt, cores: Load.cores)
      was = busy
      wasAt = at
      let f = Load.frames
      let mem = f.total == 0 ? 0 : Int((min(f.total &- min(f.free, f.total), f.total) &* 100 &+ f.total / 2) / f.total)
      let gauges = [Gauge(name: "Processor", fraction: Float(cpu) / 100, reading: "\(cpu)%"),
                    Gauge(name: "Memory", fraction: Float(mem) / 100, reading: "\(mem)%")]
      session.deliver {
        bar.gauges = gauges
        if !logged {
          logged = true
          Log.write("athanor: deskbar: gauges processor \(cpu)% memory \(mem)%\n")
        }
      }
      wake()
    }
  }.release()
  // Its settings, as they change.
  if var w = Settings.watch(ns) {
    _ = try Thread.spawn {
      while let e = try? w.nextEvent() {
        guard case .changed(let c) = e, Settings.touches(c, "Deskbar") else { continue }
        let hours = Settings.value(Settings.clock24, ns).bool ?? true
        session.deliver { clock24 = hours; clockAt = nil }
      }
    }.release()
  }
  var shown = false, gauged = false
  var reported = false
  var menuRead = false, menuSaid = false
  var panelAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  session.afterFrame = {
    if !shown, session.shows("VectraOS"), session.shows("Clock"), session.shows("About VectraOS") {
      shown = true
      Log.write("athanor: deskbar: shows its menu, clock and windows\n")
    }
    if !gauged, bar.gauges.count == 2, !bar.gauges[0].reading.isEmpty, !bar.gauges[1].reading.isEmpty {
      gauged = true
      Log.write("athanor: deskbar: gauges drawn \(bar.gauges[0].name) \(bar.gauges[0].reading) \(bar.gauges[1].name) \(bar.gauges[1].reading)\n")
    }
    // The Recent lists and the apps again as the menu opens.
    if bar.open == .apps {
      if !menuRead { bar.recent = recentLists(ns); readApps() }
      menuRead = true
    } else if bar.open == nil {
      menuRead = false
    }
    // The panel sized to what it shows, and where it is: the room its menus have beside it. The window list and the screen are in device
    // pixels, the panel is laid out in logical ones at its scale.
    let k = Float(panel.scale) / 120
    let h = Int32(bar.height(panel.runner.ui.painter).rounded(.up))
    let me = try? host.windows?.entries().first(where: { $0.app == "Deskbar" && $0.panel })
    if Int32(panel.runner.ui.height) != h, let me {
      try? host.windows?.resize(id: me.id, width: UInt32((Theme.cqw(15) * k).rounded()), height: UInt32((Float(h) * k).rounded()))
    }
    if let a = me?.area {
      panelAt = (a.x, a.y, a.width, a.height)
      bar.place = (Float(a.x) / k, Float(a.y) / k, Float(a.width) / k, Float(a.height) / k, Float(screen.width) / k, Float(screen.height) / k)
    }
    if let n = panel.runner.ui.access.first(where: { $0.label == "Clock" }) {
      let at = (x: Int32((n.x * k).rounded()), y: Int32((n.y * k).rounded()), width: Int32((n.width * k).rounded()),
                height: Int32((n.height * k).rounded()))
      if clockAt.map({ $0 != at }) ?? true {
        clockAt = at
        panel.showClock(x: at.x, y: at.y, width: at.width, height: at.height, hours24: clock24)
      }
    }
    // Where the panel and an open menu's rows are, for `status`; the first menu opened is said in the log.
    let text = StatusReport.make(panel: panelAt, scale: panel.scale, access: panel.runner.ui.access, menuOpen: bar.open != nil,
                                 lamp: bar.capturing)
    status.text.withLock { $0 = text }
    if bar.open == .apps, !menuSaid, let p = panelAt, session.shows("Drawer"), session.shows("Restart") {
      menuSaid = true
      Log.write("athanor: deskbar: menu open beside the panel at \(p.x), \(panel.popupCount) popups\n")
    }
    if !reported {
      reported = true
      Log.write("athanor: deskbar: panel drawn, \(bar.apps.count) apps\n")
    }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(code: try run(startup)) } catch { Log.write("athanor: deskbar: FAILED\n"); Process.exit(code: 1) }
}
