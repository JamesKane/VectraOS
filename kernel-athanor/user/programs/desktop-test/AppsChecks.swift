// [BM] The desktop-test in its apps mode (`arg apps`): the shell apps are running in windows beside it, and it judges what they put on the screen
// (ScreenChecks.swift) and what keys and the pointer do to them (InputChecks.swift). The apps' own boot lines say what each one drew; these are
// the checks on the composed frame and on input, each named. Every check waits on state (the list, settled pixels), never on a time.
import IPC
import Node
import Radharc
import Sys

func appsChecks(_ ns: Namespace) -> Never {
  guard let cap = try? ns.connect("/svc/windows/windows"), let session = try? IPCSession.attach(to: cap) else {
    Process.fail("apps-test: FAILED: /svc/windows/windows")
  }
  var windows = RadharcIPC.WindowsClient(session: session)
  let titles = ["About VectraOS", "Inspector", "Keyboard", "Taisce", "Guide", "vt", "System log", "Deskbar", "Notices"]
  for t in titles {
    let listed = until { entry(&windows, t) != nil }
    appsCheck(listed, "\(t): its window is listed")
  }
  screenChecks(ns, &windows, titles: titles)
  inputChecks(ns, &windows)
  for e in ((try? windows.entries()) ?? []) {
    Log.write("athanor: apps-test: left: \(e.id) '\(e.title)' focused \(e.focused)\n")
  }
  if appsFailures == 0 {
    Log.write("athanor: apps-test: \(appsChecksRun) checks passed\n")
  } else {
    Log.write("athanor: apps-test: \(appsChecksRun - appsFailures) of \(appsChecksRun) checks passed, \(appsFailures) FAILED\n")
  }
  Process.exit(appsFailures == 0 ? 0 : 1)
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
