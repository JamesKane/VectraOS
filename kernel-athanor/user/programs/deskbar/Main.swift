// SPDX-License-Identifier: BSD-3-Clause

// deskbar: the panel at the screen's top right (deskbar(4)), a Kit app over KitPlatform: the apps the launcher can start (its `apps`, started
// with `ctl start`), the windows Radharc has (the `windows` leaf, as it changes) grouped by app, and the clock Radharc draws where the panel
// leaves room. No gauges, recent lists, drawer or capture lamp yet.

import DeskbarApp
import IPC
import Kit
import KitPlatform
import Node
import Radharc
import Sys

final class Host: DeskbarHost {
  let ns: Namespace
  var windows: RadharcIPC.WindowsClient?
  init(ns: Namespace) { self.ns = ns }

  func start(_ service: String) {
    guard var ctl = try? ns.open("/svc/launcher/ctl"), (try? ctl.writeText("start \(service)")) != nil else {
      Log.write("athanor: deskbar: start \(service): refused\n")
      return
    }
    Log.write("athanor: deskbar: started \(service)\n")
  }
  func top(_ window: UInt32) { try? windows?.top(id: window) }
  func hide(_ window: UInt32) { try? windows?.hide(id: window) }
  func show(_ window: UInt32) { try? windows?.show(id: window) }
  func close(_ window: UInt32) { try? windows?.close(id: window) }
  func find() {}
  func open(recent item: String, kind: RecentKind) {}
  func workspace(_ n: Int) { try? windows?.workspace(UInt32(n)) }
  func drawer() {}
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

func run(_ startup: UInt64) throws -> UInt64 {
  var started = try Startup.run(at: startup)
  let ns = Namespace()
  var i = 0
  while i < started.names.count {
    if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try ns.mount(h, at: started.names[i]) }
    i += 1
  }
  let session = try Session()
  session.appName = "Deskbar"
  let host = Host(ns: ns)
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
  var clockAt: (x: Int32, y: Int32, width: Int32, height: Int32)?
  var reported = false
  session.afterFrame = {
    // The panel sized to what it shows.
    let h = Int32(bar.height(panel.runner.ui.painter).rounded(.up))
    if Int32(panel.runner.ui.height) != h, let me = try? host.windows?.entries().first(where: { $0.app == "Deskbar" && $0.panel }) {
      try? host.windows?.resize(id: me.id, width: UInt32(Theme.cqw(15)), height: UInt32(h))
    }
    if let n = panel.runner.ui.access.first(where: { $0.label == "Clock" }) {
      let at = (x: Int32(n.x), y: Int32(n.y), width: Int32(n.width), height: Int32(n.height))
      if clockAt.map({ $0 != at }) ?? true {
        clockAt = at
        panel.showClock(x: at.x, y: at.y, width: at.width, height: at.height, hours24: true)
      }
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
  do { Process.exit(try run(startup)) } catch { Log.write("athanor: deskbar: FAILED\n"); Process.exit(1) }
}
