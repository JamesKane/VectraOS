// [BM] Input to the shell apps, sent as the harness sends it (`qemu:` lines become virtio-input events): the pointer to a window brings it focus,
// keys reach the focused window, and the shortcuts the apps define act. Judged by the windows list, by pixels, and by the apps' own log lines.
import IPC
import Node
import Radharc
import Sys

/// Whether (x, y) is inside `a`.
func inside(_ a: RadharcIPC.Area, _ x: Int, _ y: Int) -> Bool {
  x >= Int(a.x) && y >= Int(a.y) && x < Int(a.x) + Int(a.width) && y < Int(a.y) + Int(a.height)
}

/// Moves the pointer to (x, y) and presses and releases the button there; false if the pointer didn't get there.
func clickAt(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  let p = statusNumbers(ns, "pointer")
  guard p.count == 2 else { return false }
  if p != [x, y] {
    print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
    guard until({ statusNumbers(ns, "pointer") == [x, y] }) else { return false }
  }
  let pointer = statusNumbers(ns, "keys")
  print("qemu: mouse_button 1")
  print("qemu: mouse_button 0")
  return until { statusNumbers(ns, "keys") != pointer }
}

/// A key chord: `modifier` held, `key` pressed and released.
func chord(_ modifier: String, _ key: String) {
  print("qemu: keydown \(modifier)")
  print("qemu: sendkey \(key)")
  print("qemu: keyup \(modifier)")
}

func inputChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient) {
  // Focus by click: the window beneath is clicked where the one on top doesn't cover it.
  if let under = entry(&windows, "Inspector"), let over = entry(&windows, "About VectraOS") {
    try? windows.top(id: under.id)
    try? windows.top(id: over.id)
    appsCheck(until { entry(&windows, "About VectraOS")?.focused == true }, "About VectraOS: focused once raised")
    var at: (Int, Int)? = nil
    for (dx, dy) in [(6, 6), (Int(under.area.width) - 6, 6), (6, Int(under.area.height) - 6)] {
      if !inside(over.area, Int(under.area.x) + dx, Int(under.area.y) + dy) { at = (Int(under.area.x) + dx, Int(under.area.y) + dy); break }
    }
    if let (x, y) = at {
      appsCheck(clickAt(ns, x, y), "the pointer reaches Inspector's corner")
      appsCheck(until { entry(&windows, "Inspector")?.focused == true }, "a click in Inspector focuses it")
      appsCheck(entry(&windows, "About VectraOS")?.focused == false, "and About VectraOS no longer has the focus")
    } else {
      appsCheck(false, "Inspector has a corner About VectraOS doesn't cover")
    }
  }
  // Keys to the focused window: vt echoes what is typed, judged by its pixels. Its content, every other pixel, is read from a complete
  // frame before the keys and from each complete frame after that one, until one shows new ink as wide as the thirteen
  // characters typed (the cursor, which moves along, is one cell).
  if let vt = entry(&windows, "vt") {
    // The notices drawer, which another program's run may have opened, stays above the windows and may cover vt's lines: closed first.
    if holds(ns.readText("/svc/notices/status") ?? "", "\ndrawer open\n") {
      _ = ns.writeText("/svc/notices/ctl", "drawer")
      appsCheck(until { entry(&windows, "Drawer") == nil }, "vt: the notices drawer is closed before the keys")
    }
    try? windows.top(id: vt.id)
    appsCheck(until { entry(&windows, "vt")?.focused == true }, "vt: focused once raised")
    // The whole of its content left of the panel (whose gauges change), as far as the screen goes.
    let at = entry(&windows, "vt")?.area ?? vt.area
    let screen = screenSize(ns)
    let right = min(Int(at.x) + Int(at.width), entry(&windows, "Deskbar").map { Int($0.area.x) } ?? screen.width, screen.width)
    let bottom = min(Int(at.y) + Int(at.height), screen.height)
    let strip = RadharcIPC.Area(x: at.x, y: at.y, width: Int32(max(right - Int(at.x), 2)), height: Int32(max(bottom - Int(at.y), 2)))
    let (cols, rows) = (Int(strip.width) / 2, Int(strip.height) / 2)
    let before = frameRead(ns, strip, cols: cols, rows: rows, after: framesNow(ns), strictly: false)
    appsCheck(before != nil, "vt: its content is read from one complete frame")
    let routed = statusNumbers(ns, "keys").first ?? 0
    print("qemu: sendkey a t h a n o r minus t y p e d")
    appsCheck(untilSlow { (statusNumbers(ns, "keys").first ?? 0) >= routed + 13 }, "vt: Radharc routes the 13 keys typed to it")
    // From the frame after the one read before: the echo may already have been composed by the time the keys are counted.
    var widest = 0
    var echoed = false
    if let b = before {
      _ = frameUntil(ns, strip, cols: cols, rows: rows, after: b.frame, strictly: true) { now in
        widest = max(widest, newInkColumns(b.pixels, now, cols: cols, rows: rows))
        return widest >= 24
      }
      echoed = widest >= 24
    }
    if !echoed {
      Log.write("athanor: apps-test: vt: the widest new ink was \(widest) of \(cols) columns, strip \(strip.x) \(strip.y) \(strip.width) \(strip.height)\n")
      for e in ((try? windows.entries()) ?? []) {
        Log.write("athanor: apps-test: vt: listed \(e.id) '\(e.title)' at \(e.area.x) \(e.area.y) \(e.area.width) \(e.area.height)\n")
      }
    }
    appsCheck(echoed, "vt: the typed text is on the screen, new ink across \(widest) of its columns")
  }
  // The shortcuts the apps define: Ctrl-W closes Preferences, Ctrl-Q quits About and Inspector. The window leaves the list.
  for (title, key) in [("Keyboard", "w"), ("About VectraOS", "q"), ("Inspector", "q")] {
    guard let e = entry(&windows, title) else { continue }
    try? windows.top(id: e.id)
    appsCheck(until { entry(&windows, title)?.focused == true }, "\(title): focused once raised")
    let keysBefore = statusNumbers(ns, "keys").first ?? 0
    chord("ctrl", key)
    let gone = until { entry(&windows, title) == nil }
    if !gone {
      Log.write("athanor: apps-test: \(title): keys routed \(keysBefore) then \(statusNumbers(ns, "keys").first ?? 0), focused \(statusNumbers(ns, "focused").first ?? 0)\n")
    }
    appsCheck(gone, "\(title): Ctrl-\(key.uppercased()) takes its window away")
  }
}

/// Polls `done` until it holds, for up to forty seconds (keys typed through QEMU's emulated keyboard on a slow host come late).
func untilSlow(_ done: () -> Bool) -> Bool {
  let deadline = Clock.monotonic() + 40_000_000_000
  while !done() {
    if Clock.monotonic() > deadline { return false }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  return true
}

/// The columns of a grid where `after` has ink (a colour other than `before`'s ground) on a sample that was ground in `before`, in any row.
func newInkColumns(_ before: [UInt32], _ after: [UInt32], cols: Int, rows: Int) -> Int {
  let ground = look(before).ground
  var n = 0
  for c in 0..<cols {
    var r = 0
    while r < rows {
      let i = r * cols + c
      if i < after.count && i < before.count && before[i] == ground && after[i] != ground { n += 1; break }
      r += 1
    }
  }
  return n
}
