// [BM] The desktop-test in its apps mode (`arg apps`): the shell apps are running in windows beside it, and it judges what they put on the screen
// (ScreenChecks.swift), what keys and the pointer do to them (InputChecks.swift), and the panel's menu, the drawer and the capture lamp
// (DeskbarChecks.swift). The apps' own boot lines say what each one drew; these are
// the checks on the composed frame and on input, each named. Every check waits on state (the list, pixels from complete frames), never on a time.
import IPC
import Node
import Radharc
import Sys

func appsChecks(_ ns: Namespace) -> Never {
  guard let cap = try? ns.connect("/svc/windows/windows"), let session = try? IPCSession.attach(to: cap) else {
    Process.fail("apps-test: FAILED: /svc/windows/windows")
  }
  var windows = RadharcIPC.WindowsClient(session: session)
  // A notice that stays (a warning's slip doesn't expire), so the slips' panel is up whenever the checks reach it.
  appsCheck(ns.writeText("/svc/notices/post", "apps-test\ttitle=checking lamp=warn\n"), "Notices: takes a warning of the test's")
  let titles = ["About VectraOS", "Inspector", "Keyboard", "Taisce", "Guide", "vt", "System log", "Deskbar", "Notices"]
  for t in titles {
    let listed = until { entry(&windows, t) != nil }
    appsCheck(listed, "\(t): its window is listed")
  }
  screenChecks(ns, &windows, titles: titles)
  // Taisce's own run opens a Find window and then the folder home, each taking the focus as it comes; the focus checks wait for the
  // last of them, so no window arrives in their middle. Not a check here: Taisce's run judges its windows itself.
  if !untilSlow({ entry(&windows, "home") != nil }) {
    Log.write("athanor: apps-test: Taisce's folder window home never came; the focus checks may race it\n")
  }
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
