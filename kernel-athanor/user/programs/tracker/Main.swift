// SPDX-License-Identifier: BSD-3-Clause

// tracker: the files in a window (tracker(4)), a Kit app over KitPlatform: the data volume's root as a folder window, fed by a thread that
// waits on the folder's watch. One window: the folders and queries Tracker would open in more are not opened.

import Fs
import IPC
import Kit
import KitPlatform
import Node
import Sys
import Tracker
import TrackerApp

final class Host: TrackerHost {
  func open(folder path: String) {}
  func open(query path: String) {}
  func run(_ query: QueryWindow) {}
  func close(_ window: any App) {}
  func quit() {}
  func route(_ path: String, type: String) -> String? { "no plumber yet" }
  func addOns() -> [AddOn] { [] }
  func run(addOn service: String, paths: [String]) -> String? { "no add-ons" }
}

func volume(_ ns: Namespace) throws -> Volume {
  let cap = try ns.connect("/data")
  return Volume(root: try FsIPC.DirectoryClient(connect: cap))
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
  session.appName = "Tracker"
  let host = Host()
  let app = try FolderWindow(path: "", volume: try volume(ns), host: host)
  try session.open(ns, app, width: 640, height: 420)
  _ = try Feed.folder("", volume: try volume(ns), window: app, wake: session.waker)
  var reported = false
  session.afterFrame = {
    if !reported && app.loaded {
      reported = true
      Log.write("athanor: tracker: window drawn, \(app.folder.entries.count) entries\n")
    }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(try run(startup)) } catch { Log.write("athanor: tracker: FAILED\n"); Process.exit(1) }
}
