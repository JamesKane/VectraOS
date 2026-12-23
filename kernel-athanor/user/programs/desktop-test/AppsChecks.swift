// [BM] The desktop-test in its apps mode (`arg apps`): the shell apps are running in windows beside it, and it judges what they put on the screen
// (ScreenChecks.swift), what keys and the pointer do to them (InputChecks.swift), and the panel's menu, the drawer and the capture lamp
// (DeskbarChecks.swift), and what each app's `status` says it shows, made after its frames. Each check is named, and waits on state (the
// list, a status, pixels from complete frames), never on a time.
import Fs
import IPC
import Node
import Radharc
import Settings
import Sys
import VX

func appsChecks(_ ns: Namespace) -> Never {
  guard let cap = try? ns.connect("/svc/windows/windows") else {
    Process.fail("apps-test: FAILED: /svc/windows/windows")
  }
  var windows = RadharcIPC.WindowsClient(channel: cap)
  // A notice that stays (a warning's slip doesn't expire), so the slips' panel is up whenever the checks reach it.
  appsCheck(ns.writeText("/svc/notices/post", "title=checking lamp=warn\n"), "Notices: takes a warning of the test's")
  appsCheck(until { statusHas(ns, "notices", " warn checking\n") }, "Notices: shows the slip, its lamp and its title")
  appsCheck(until { statusHas(ns, "notices", "\nclipboard open\n") }, "Notices: follows the clipboard")
  // The terminal shows only rc's prompt, too little ink to judge: some text for its window, through its `text` file.
  var lines = ""
  for _ in 0..<8 { lines += "the quick brown fox jumps over the lazy dog and back again\n" }
  appsCheck(until { ns.writeText("/mnt/wsys/wsys/1/text", lines) }, "Terminal: its window takes text written to its file")
  statusChecks(ns)
  trackerChecks(ns, &windows)
  let titles = ["About VectraOS", "Inspector", "Keyboard", "Taisce", "Guide", "Terminal", "System log", "Deskbar", "Notices"]
  for t in titles {
    let listed = until { entry(&windows, t) != nil }
    appsCheck(listed, "\(t): its window is listed")
  }
  screenChecks(ns, &windows, titles: titles)

  inputChecks(ns, &windows)
  deskbarChecks(ns, &windows)
  for e in ((try? windows.entries()) ?? []) {
    Log.write("athanor: apps-test: left: \(e.id) '\(e.title)' focused \(e.focused)\n")
  }
  if appsFailures == 0 {
    Log.write("athanor: apps-test: \(appsChecksRun) checks passed\n")
  } else {
    Log.write("athanor: apps-test: \(appsChecksRun - appsFailures) of \(appsChecksRun) checks passed, \(appsFailures) FAILED\n")
  }
  Process.exit(code: appsFailures == 0 ? 0 : 1)
}

/// Whether `/svc/<app>/status` holds `text`.
func statusHas(_ ns: Namespace, _ app: String, _ text: String) -> Bool {
  holds("\n" + (ns.readText("/svc/" + app + "/status") ?? ""), text)
}

/// What the apps say their last frames show.
func statusChecks(_ ns: Namespace) {
  // About is an app: it starts only when asked, and no manifest may mount an app's tree, so its window and Deskbar's row speak for it.
  appsCheck(ns.writeText("/svc/launcher/ctl", "start about"), "About: the launcher starts it when asked")
  appsCheck(until { statusHas(ns, "inspector", "\nready\n") && statusHas(ns, "inspector", " inspector\n") }, "Inspector: shows its rows, itself among them")
  appsCheck(until { statusHas(ns, "preferences", "\narea Keyboard\nready\n") && statusHas(ns, "preferences", "\n" + Settings.all.filter { $0.area == "Keyboard" }[0].name + " ") },
            "Preferences: shows the Keyboard's settings")
  appsCheck(until { statusHas(ns, "guide", "\nplace contents\n") && !statusHas(ns, "guide", "\npages 0\n") }, "Guide: shows its Contents")
  appsCheck(until { statusHas(ns, "guide", "\nport man\n") }, "Guide: listens on the plumber's man port")
  appsCheck(until { statusHas(ns, "deskbar", "\nready\n") && statusHas(ns, "deskbar", "\nrunning About ") }, "Deskbar: lists the running apps")
  appsCheck(until { deskbarRows(ns, "clock").first?.place.count == 4 }, "Deskbar: gives Radharc the clock's place")
  appsCheck(until { gauge(ns, "Processor") && gauge(ns, "Memory") }, "Deskbar: its gauges read the processor's load and the memory in use")
}

/// Whether Deskbar's status has a reading (a percentage, not a dash) for the gauge `name`.
func gauge(_ ns: Namespace, _ name: String) -> Bool {
  let want = Array(("gauge " + name + " ").utf8)
  for line in Array((ns.readText("/svc/deskbar/status") ?? "").utf8).split(separator: 0x0A) where line.starts(with: want) {
    return line.last == UInt8(ascii: "%")
  }
  return false
}

/// Tracker: what Deskbar's Find and a Recent folder send the plumber opens its windows, and a document opened in one goes to its reader.
func trackerChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient) {
  func plumb(_ type: String, _ data: String) -> Bool {
    let m = RouteMessage(src: "apps-test", wdir: "/", type: type, data: data, attrs: [])
    // (Refused until the port's reader is there.)
    return until { if var f = try? ns.open("/mnt/plumb/send") { (try? f.write(offset: 0, m.packed)) != nil } else { false } }
  }
  // A program the plumber starts is the launcher's to know: one that crashes leaves its record.
  appsCheck(ns.writeText("/mnt/plumb/rules", "type is text\ndata matches 'zcrash'\nplumb to zcrash\nplumb start crash-victim null\n") && plumb("text", "zcrash"),
            "Plumber: a rule starts a program that crashes")
  appsCheck(until { holds(ns.readText("/svc/launcher/crash") ?? "", "program=crash-victim") }, "Plumber: and the launcher has its record")
  appsCheck(until { statusHas(ns, "tracker", "\nready\n") }, "Tracker: its desktop has listed the volume")
  appsCheck(entry(&windows, "Taisce")?.desktop == true, "Tracker: its window of the volume's root is the desktop")
  var made = false
  if let ch = try? ns.connect("/data") {
    var data = FsIPC.DirectoryClient(channel: ch)
    if (try? data.directory("papers")) == nil { _ = try? data.makeDirectory("papers") }
    if var papers = try? data.directory("papers") {
      if (try? papers.file("a.md")) == nil, var f = try? papers.makeFile("a.md") { _ = try? f.write(Array("# a.md\n".utf8)) }
      made = (try? papers.file("a.md")) != nil
    }
  }
  appsCheck(made, "Tracker: a folder with a document in it, for its checks")
  appsCheck(plumb("tracker/find", "find") && until { entry(&windows, "Find") != nil }, "Tracker: Find opens a query's window")
  appsCheck(plumb("text", "/data/papers") && until { entry(&windows, "papers") != nil }, "Tracker: a plumbed folder opens its window")
  appsCheck(until { Recent.list(Recent.folders, ns).first.map { $0.utf8.elementsEqual("/data/papers".utf8) } == true },
            "Tracker: the folder opened is the first of the Recent ones")
  if let w = entry(&windows, "papers") {
    try? windows.top(id: w.id)
    appsCheck(until { entry(&windows, "papers")?.focused == true }, "Tracker: the folder's window has the focus")
    // Its one document selected and opened, by the keys; again until its listing is in. The reader it goes to is this test, on the port the
    // plumber's rules send a document to.
    var port = try? ns.open("/mnt/plumb/edit")
    appsCheck(port != nil, "Tracker: the plumber has the port documents go to")
    appsCheck(untilSlow {
      chord("ctrl", "a")
      chord("ctrl", "o")
      sleep(until: Clock.monotonic() + 1_000_000_000)
      return Recent.list(Recent.documents, ns).first.map { holds($0, "/data/papers/a.md") } == true
    }, "Tracker: a document opened in it is plumbed and noted")
    let message = (try? port?.read(offset: 0, max: 4096)) ?? []
    appsCheck(holds(String(decoding: message, as: UTF8.self), "/data/papers/a.md"), "Tracker: the message its reader gets names the document")
  }
}

nonisolated(unsafe) var appsChecksRun = 0
nonisolated(unsafe) var appsFailures = 0

/// One named check of the apps' mode (the name says what is judged, so a failure reads as a sentence).
func appsCheck(_ condition: Bool, _ name: String) {
  appsChecksRun += 1
  if !condition {
    appsFailures += 1
    Log.write("athanor: apps-test: FAILED: \(name)\n")
  }
}
