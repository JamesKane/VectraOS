// SPDX-License-Identifier: BSD-3-Clause

// bin/inspector (inspector(4), D115): the Inspector an app in
// Deskbar's menu (its manifest's `app Inspector`). A thread reads /proc
// (proc(4): each process's status line) once a second while someone is at
// the desktop and hands the lines to the window. While nobody is
// (Radharc's `idle`, D114), it waits on a counter the idle file's thread
// rings, so an empty desk wakes it for nothing.
//
// Its tree's `status` says what it shows, for its boot test: `ready`,
// `processes N`, `reads N`, `desktop idle` or `active`, a line a process
// (`process PID NAME`), a line for each one's group (`group PID GROUP`), `view groups` or `view list`, a line a heading (`heading GROUP N open` or `folded`), `wakeups N` and `wake pending|none` (whether its loop's next wait ends at a deadline), and
// `reader parked|reading N`, the thread that reads /proc and the reads it has made. With INSPECTOR_TEST
// in its environment it logs `processes` and `desktop` as they change.
//
// Where nothing serves /proc, its list is the launcher's services (`/svc/launcher/status`), numbered in order, with no
// times or memory.

import IPC
import InspectorApp
import Kit
import KitPlatform
import Node
import Sys
import VX

func fail(_ what: String) -> Never {
  print("inspector: FAILED: \(what)")
  Process.exit(code: 1)
}

/// What the threads bring the main thread, and what `status` says.
final class Inbox: @unchecked Sendable {
  let lines = Locked<([ProcLine], Int64, [AboutEntry])?>(nil)
  /// Whether the desktop is idle, when that changed.
  let idle = Locked<Bool?>(nil)
  /// Whether it is now, for the reader.
  let resting = Locked(false)
  let status = Locked("")
  /// The reader's /proc reads made, and whether it waits for the desk to be busy again.
  let performed = Locked(0)
  let parked = Locked(false)
  /// Rung each time someone comes to the desktop or leaves it.
  let bell: Counter
  init(bell: consuming Counter) { self.bell = bell }
}

/// What the launcher and devmgr say each service's job is (D218): their `about` files, devmgr's only where it runs.
func readAbout(_ ns: Namespace) -> [AboutEntry] {
  var out: [AboutEntry] = []
  for path in ["/svc/launcher/about", "/svc/devmgr/about"] {
    guard var f = try? ns.open(path), let text = try? f.readText() else { continue }
    out.append(contentsOf: AboutEntry.parse(text))
  }
  return out
}

/// The launcher's services, a line of its `status` each (`name state ...`), as the process list.
func readServices(_ ns: Namespace) -> [ProcLine] {
  guard let text = ns.readText("/svc/launcher/status") else { return [] }
  var out: [ProcLine] = []
  for line in text.split(whereSeparator: { $0.isNewline }) {
    let w = line.split(separator: " ")
    guard w.count >= 2 else { continue }
    out.append(ProcLine(pid: UInt64(out.count + 1), name: String(w[0]), state: String(w[1]), milliseconds: 0, kib: 0))
  }
  return out
}

/// The pids under /proc; nil if it doesn't answer.
func readPids(_ ns: Namespace) -> [UInt64]? {
  guard let entries = try? ns.list("/proc") else { return nil }
  return entries.compactMap { UInt64($0.name) }
}

/// A process's status line and jobs under /proc.
func readProcess(_ ns: Namespace, _ pid: UInt64) -> ProcLine? {
  guard var f = try? ns.open("/proc/\(pid)/status"), let text = try? f.readText(), var p = ProcLine.parse(pid: pid, text) else { return nil }
  if var j = try? ns.open("/proc/\(pid)/jobs"), let jt = try? j.readText() {
    p.jobs = jt.split(whereSeparator: { $0 == " " || $0.isNewline }).compactMap { UInt64($0) }
  }
  return p
}

@main struct InspectorMain {
  static func main() {
    let start = Startup.current
    guard let ns = processNamespace() else { fail("no namespace") }
    let testing = ns.getenv("INSPECTOR_TEST") != nil
    guard let counter = try? Counter.create() else { fail("no counter") }
    let inbox = Inbox(bell: counter)
    if let export = start.export(), let dispatcher = try? IPCDispatcher() {
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: {
        inbox.status.withLock { $0 } + "reader \(inbox.parked.withLock { $0 } ? "parked" : "reading") \(inbox.performed.withLock { $0 })\n"
      })
      if (try? tree.serve(export)) != nil { _ = try? Thread.spawn { dispatcher.run() }.release() }
    }
    let proc = (try? ns.list("/proc")) != nil
    guard proc || ns.readText("/svc/launcher/status") != nil else {
      fail("no /proc and no launcher (its manifest's `mount /proc proc` or `launcher`)")
    }
    guard let session = try? Session() else { fail("no session") }
    session.appName = "Inspector"
    let app = Inspector()
    app.onQuit = { session.stop() }
    guard (try? session.open(app, width: 640, height: 420)) != nil else { fail("no window") }
    let wake = session.waker
    // Whether someone is at the desktop: each change rings the reader's bell.
    if let f = try? ns.open("/svc/windows/idle") {
      let raw = f.takeConnection().takeChannel().release()
      _ = try? Thread.spawn {
        var file = NodeIPC.NodeClient(channel: Handle(raw: raw))
        while let bytes = try? file.read(offset: 0, max: 64), !bytes.isEmpty {
          let now = bytes.starts(with: Array("idle".utf8))
          inbox.resting.withLock { $0 = now }
          try? inbox.bell.add(1)
          inbox.idle.withLock { $0 = now }
          wake()
        }
      }.release()
    }
    // /proc, once a second while someone is there.
    _ = try? Thread.spawn {
      var seen = inbox.bell.read()
      while true {
        if inbox.resting.withLock({ $0 }) {
          inbox.parked.withLock { $0 = true }
          try? inbox.bell.wait(until: seen + 1)
          inbox.parked.withLock { $0 = false }
        } else {
          let (lines, about) = proc
            ? Inspector.reading(list: { readPids(ns) }, line: { readProcess(ns, $0) }, about: { readAbout(ns) })
            : (readServices(ns), readAbout(ns))
          inbox.performed.withLock { $0 += 1 }
          inbox.lines.withLock { $0 = (lines, Clock.monotonic(), about) }
          wake()
          try? inbox.bell.wait(until: seen + 1, deadline: Clock.monotonic() + 1_000_000_000)
        }
        seen = inbox.bell.read()
      }
    }.release()
    var ready = false, reads = 0, desktopIdle = false
    var said = ""
    func report() {
      var lines: [String] = []
      if ready { lines.append("ready") }
      lines.append("processes \(app.processes.count)")
      lines.append("desktop " + (desktopIdle ? "idle" : "active"))
      let logged = lines.joined(separator: "\n")
      if testing, logged != said {
        let before = said.split(separator: "\n")
        for l in logged.split(separator: "\n") where !before.contains(l) { print("inspector: " + l) }
      }
      said = logged
      lines.append("reads \(reads)")
      for p in app.processes { lines.append("process \(p.pid) \(p.name)") }
      // Where each is listed (D218), by the launcher's and devmgr's `about`.
      for p in app.processes { lines.append("group \(p.pid) \(app.group(of: p).word)") }
      // The view, as the window has it: grouped or one plain list, and each heading shown.
      lines.append("view " + (app.grouped ? "groups" : "list"))
      for r in app.rows {
        guard case .heading(let g, let count, _, let folded) = r else { continue }
        lines.append("heading \(g.word) \(count) " + (folded ? "folded" : "open"))
      }
      let wakeups = session.wakeups
      let wake = session.hasDeadline ? "pending" : "none"
      inbox.status.withLock { $0 = lines.joined(separator: "\n") + "\nwakeups \(wakeups)\nwake \(wake)\n" }
    }
    session.beforeFrame = { _ in
      if let i = inbox.idle.withLock({ i in defer { i = nil }; return i }) {
        desktopIdle = i
        app.paused = i
      }
      if let (lines, at, about) = inbox.lines.withLock({ x in defer { x = nil }; return x }) {
        app.update(lines, at: at, about: about)
        reads += 1
      }
    }
    session.afterFrame = { _ in
      ready = true
      report()
      return false
    }
    session.onWake = { report() }
    session.run()
    Process.exit(code: 0)
  }
}
