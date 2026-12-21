// SPDX-License-Identifier: BSD-3-Clause

// inspector: the Inspector in a window (inspector(4)), a Kit app over KitPlatform. Its processes are the launcher's services (its `status` file:
// name, state, how many starts); a thread reads it once a second and wakes the loop.

import InspectorApp
import IPC
import Kit
import KitPlatform
import Node
import Sys

/// The launcher's status, a line a service, as the process list.
func readServices(_ ns: Namespace) -> [ProcLine] {
  guard let text = ns.readText("/svc/launcher/status") else { return [] }
  var out: [ProcLine] = []
  var n: UInt64 = 0
  for line in text.split(whereSeparator: { $0.isNewline }) {
    var words: [String] = []
    for w in line.split(separator: " ") { words.append(String(w)) }
    guard words.count >= 2 else { continue }
    n += 1
    out.append(ProcLine(pid: n, name: words[0], state: words[1], milliseconds: 0, kib: 0))
  }
  return out
}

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
  session.appName = "Inspector"
  let app = Inspector()
  app.onQuit = { session.stop() }
  try session.open(ns, app, width: 640, height: 420)
  let wake = session.waker
  _ = try Thread.spawn {
    while true {
      let lines = readServices(ns)
      session.deliver { app.update(lines, at: Clock.monotonic()) }
      wake()
      sleep(until: Clock.monotonic() + 1_000_000_000)
    }
  }.release()
  var shown = false
  var reported = false
  session.afterFrame = {
    if !shown, session.shows("Updates every second"), session.shows("PID"), session.count(.row) > 0 {
      shown = true
      Log.write("athanor: inspector: shows its columns and rows\n")
    }
    if !reported && !app.processes.isEmpty {
      reported = true
      Log.write("athanor: inspector: window drawn, \(app.processes.count) processes\n")
    }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(code: try run(startup)) } catch { Log.write("athanor: inspector: FAILED\n"); Process.exit(code: 1) }
}
