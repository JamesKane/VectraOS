// SPDX-License-Identifier: BSD-3-Clause

// preferences: a preference app (preferences(4)), one program for every area; its first argument names the area (Appearance, Keyboard,
// Mouse, Deskbar or Grants). Its settings are the volume's (/data/Settings/AREA); a thread waits on the folder's watch and reloads when
// another changes them.

import IPC
import Kit
import KitPlatform
import Node
import PreferencesApp
import Settings
import Sys

final class VolumeStore: SettingsStore {
  let ns: Namespace
  init(ns: Namespace) { self.ns = ns }
  func value(_ s: Setting) -> SettingValue { Settings.value(s, ns) }
  func set(_ s: Setting, _ v: SettingValue) { _ = Settings.set(s, v, ns) }
  func grants() -> [Grants.Entry] { Grants.list(ns) }
  func revoke(_ g: Grants.Entry) { _ = Grants.revoke(g.app, g.service, ns) }
}

func run(_ startup: UInt64) throws -> UInt64 {
  let started = try Startup.run(at: startup)
  let ns = Namespace()
  var i = 0
  while i < started.names.count {
    if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try ns.mount(h, at: started.names[i]) }
    i += 1
  }
  let area = started.args.count > 1 ? started.args[1] : "Keyboard"
  guard Settings.areas.contains(area) || area == Grants.area else { return 2 }
  let session = try Session()
  session.appName = area
  let app = PreferenceApp(area: area, store: VolumeStore(ns: ns))
  app.onClose = { session.stop() }
  let rows = Float(app.isGrants ? max(app.grants.count, 4) : app.settings.count)
  let height = Int32(Theme.cqw(2) + rows * Theme.cqw(3.2) + Theme.cqw(6))
  try session.open(ns, app, width: 420, height: height)
  if let watch = Settings.watch(ns) {
    var w = watch
    let wake = session.waker
    _ = try Thread.spawn {
      while let e = try? w.nextEvent() {
        guard case .changed(let c) = e, Settings.touches(c, area) else { continue }
        session.deliver { app.reload() }
        wake()
      }
    }.release()
  }
  var shown = false
  var reported = false
  session.afterFrame = {
    if !shown, session.shows("Repeat after (ms)"), session.shows("Layout"), session.shows("US English") {
      shown = true
      Log.write("athanor: preferences: shows its settings\n")
    }
    if !reported {
      reported = true
      Log.write("athanor: preferences: window drawn, area \(area), \(app.settings.count) settings\n")
    }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(code: try run(startup)) } catch { Log.write("athanor: preferences: FAILED\n"); Process.exit(code: 1) }
}
