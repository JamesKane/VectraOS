// SPDX-License-Identifier: BSD-3-Clause

// about: About VectraOS in a window (about(4)), a Kit app over KitPlatform. A thread brings it a reading once a second and wakes the loop; it
// says in the log when its window is drawn.

import AboutApp
import IPC
import Kit
import KitPlatform
import Node
import Sys

func run(_ startup: UInt64) throws -> UInt64 {
  let started = try Startup.run(at: startup)
  let ns = Namespace()
  var i = 0
  while i < started.names.count {
    if let h = started.take(HandleType.nsDir, argument: UInt32(i)) {
      try ns.mount(h, at: started.names[i])
    }
    i += 1
  }
  let session = try Session()
  session.appName = "About"
  let app = About()
  app.onQuit = { session.stop() }
  try session.open(ns, app, width: 540, height: 370)
  let wake = session.waker
  _ = try Thread.spawn {
    while true {
      var r = AboutReading()
      r.release = "VectraOS on Athanor"
      r.uptime = Clock.monotonic()
      session.deliver { app.update(r) }
      wake()
      sleep(until: Clock.monotonic() + 1_000_000_000)
    }
  }.release()
  var shown = false
  var reported = false
  session.afterFrame = {
    if !shown, session.shows("System"), session.shows("Uptime") {
      shown = true
      Log.write("athanor: about: shows System and Uptime\n")
    }
    if !reported {
      reported = true
      Log.write("athanor: about: window drawn, \(session.size.width)x\(session.size.height), \(app.sections.count) sections\n")
    }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(code: try run(startup)) } catch { Log.write("athanor: about: FAILED\n"); Process.exit(code: 1) }
}
