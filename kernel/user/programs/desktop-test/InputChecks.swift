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

/// Whether a click at (x, y) may land on `e`: for a decorated window its frame (the border, and the tab above), taken twice the scene's
/// size so a theme's larger frame is inside it too. A panel is undecorated, but sizes itself to what it shows and grows down from where
/// it is (Deskbar by a row when a window opens, which it hears of after the list has it; the slips' panel by a slip): all of its columns
/// below its top, so a point chosen from the list is still free at the click.
func mayTake(_ e: RadharcIPC.WindowEntry, _ x: Int, _ y: Int) -> Bool {
  let a = e.area
  if e.desktop { return inside(a, x, y) }
  if e.panel { return x >= Int(a.x) && x < Int(a.x) + Int(a.width) && y >= Int(a.y) }
  let side = 2 * Scene.border, top = 2 * (Scene.tabHeight + Scene.border)
  return x >= Int(a.x) - side && y >= Int(a.y) - top && x < Int(a.x) + Int(a.width) + side && y < Int(a.y) + Int(a.height) + side
}

/// A point in window `id`'s content that no window above it may take (the list is bottom to top: the slips' panel and the drawer are in
/// it), scanned from its top left; nil if every one is covered.
func uncoveredPoint(_ list: [RadharcIPC.WindowEntry], _ id: UInt32) -> (Int, Int)? {
  guard let i = list.firstIndex(where: { $0.id == id }) else { return nil }
  let a = list[i].area, above = list[(i + 1)...]
  var y = Int(a.y) + 6
  while y < Int(a.y) + Int(a.height) - 6 {
    var x = Int(a.x) + 6
    while x < Int(a.x) + Int(a.width) - 6 {
      if !above.contains(where: { mayTake($0, x, y) }) { return (x, y) }
      x += 8
    }
    y += 8
  }
  return nil
}

/// Moves the pointer to (x, y) and presses and releases the button there; false if the pointer didn't get there.
func clickAt(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  let p = statusNumbers(ns, "pointer")
  guard p.count == 2 else { return false }
  if p != [x, y] {
    print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
    guard until({ statusNumbers(ns, "pointer") == [x, y] }) else { return false }
  }
  let buttons = buttonsRouted(ns)
  print("qemu: mouse_button 1")
  print("qemu: mouse_button 0")
  return until { buttonsRouted(ns) >= buttons + 2 }
}

/// A key chord: `modifier` held, `key` pressed and released.
func chord(_ modifier: String, _ key: String) {
  print("qemu: keydown \(modifier)")
  print("qemu: sendkey \(key)")
  print("qemu: keyup \(modifier)")
}

func inputChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient) {
  // Focus by click: the window beneath is clicked where nothing above it may take the click: not About VectraOS on top of it, nor a
  // panel (Deskbar and the slips' panel stay above every window, and grow as they will).
  if let under = entry(&windows, "Inspector"), let over = entry(&windows, "About VectraOS") {
    // Where each opened depends on which program was up first, and About may cover all of Inspector that the panels leave: it is moved
    // down and right of Inspector's top left corner, past the frame `mayTake` allows it.
    let to = (x: under.area.x + 60, y: under.area.y + 120)
    appsCheck((try? windows.move(id: over.id, x: to.x, y: to.y)) != nil
      && until { entry(&windows, "About VectraOS").map { $0.area.x == to.x && $0.area.y == to.y } ?? false }, "About VectraOS: moved off Inspector's corner")
    try? windows.top(id: under.id)
    try? windows.top(id: over.id)
    appsCheck(until { entry(&windows, "About VectraOS")?.focused == true }, "About VectraOS: focused once raised")
    let at = uncoveredPoint((try? windows.entries()) ?? [], under.id)
    if let (x, y) = at {
      appsCheck(clickAt(ns, x, y), "the pointer reaches Inspector's corner")
      let focused = until { entry(&windows, "Inspector")?.focused == true }
      if !focused {
        Log.write("athanor: apps-test: clicked Inspector at \(x) \(y)\n")
        for e in ((try? windows.entries()) ?? []) {
          Log.write("athanor: apps-test: listed \(e.id) '\(e.title)' at \(e.area.x) \(e.area.y) \(e.area.width) \(e.area.height)\n")
        }
      }
      appsCheck(focused, "a click in Inspector focuses it")
      appsCheck(entry(&windows, "About VectraOS")?.focused == false, "and About VectraOS no longer has the focus")
    } else {
      for e in ((try? windows.entries()) ?? []) {
        Log.write("athanor: apps-test: listed \(e.id) '\(e.title)' at \(e.area.x) \(e.area.y) \(e.area.width) \(e.area.height)\n")
      }
      appsCheck(false, "Inspector has a point no window above it covers")
    }
  }
  // Keys to the focused window: the terminal echoes what is typed, judged by its pixels. Its content, every other pixel, is read from a complete
  // frame before the keys and from each complete frame after that one, until one shows new ink as wide as the thirteen
  // characters typed (the cursor, which moves along, is one cell).
  if let window = entry(&windows, "Terminal") {
    // The notices drawer, which another program's run may have opened, stays above the windows and may cover the terminal's lines: closed first.
    if holds(ns.readText("/svc/notices/status") ?? "", "\ndrawer open\n") {
      _ = ns.writeText("/svc/notices/ctl", "drawer")
      appsCheck(until { entry(&windows, "Drawer") == nil }, "Terminal: the notices drawer is closed before the keys")
    }
    try? windows.top(id: window.id)
    appsCheck(until { entry(&windows, "Terminal")?.focused == true }, "Terminal: focused once raised")
    // The whole of its content left of the panel (whose gauges change), as far as the screen goes.
    let at = entry(&windows, "Terminal")?.area ?? window.area
    let screen = screenSize(ns)
    let right = min(Int(at.x) + Int(at.width), entry(&windows, "Deskbar").map { Int($0.area.x) } ?? screen.width, screen.width)
    let bottom = min(Int(at.y) + Int(at.height), screen.height)
    let strip = RadharcIPC.Area(x: at.x, y: at.y, width: Int32(max(right - Int(at.x), 2)), height: Int32(max(bottom - Int(at.y), 2)))
    let (cols, rows) = (Int(strip.width) / 2, Int(strip.height) / 2)
    let before = frameRead(ns, strip, cols: cols, rows: rows, after: framesNow(ns), strictly: false)
    appsCheck(before != nil, "Terminal: its content is read from one complete frame")
    let routed = statusNumbers(ns, "keys").first ?? 0
    print("qemu: sendkey a t h a n o r minus t y p e d")
    appsCheck(untilSlow { (statusNumbers(ns, "keys").first ?? 0) >= routed + 13 }, "Terminal: Radharc routes the 13 keys typed to it")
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
      Log.write("athanor: apps-test: Terminal: the widest new ink was \(widest) of \(cols) columns, strip \(strip.x) \(strip.y) \(strip.width) \(strip.height)\n")
      for e in ((try? windows.entries()) ?? []) {
        Log.write("athanor: apps-test: Terminal: listed \(e.id) '\(e.title)' at \(e.area.x) \(e.area.y) \(e.area.width) \(e.area.height)\n")
      }
    }
    appsCheck(echoed, "Terminal: the typed text is on the screen, new ink across \(widest) of its columns")
  }
  // The shortcuts the apps define: Alt-W closes Preferences, Alt-Q quits About and Inspector. The window leaves the list.
  for (title, key) in [("Keyboard", "w"), ("About VectraOS", "q"), ("Inspector", "q")] {
    guard let e = entry(&windows, title) else { continue }
    try? windows.top(id: e.id)
    appsCheck(until { entry(&windows, title)?.focused == true }, "\(title): focused once raised")
    let keysBefore = statusNumbers(ns, "keys").first ?? 0
    chord("alt", key)
    let gone = until { entry(&windows, title) == nil }
    if !gone {
      Log.write("athanor: apps-test: \(title): keys routed \(keysBefore) then \(statusNumbers(ns, "keys").first ?? 0), focused \(statusNumbers(ns, "focused").first ?? 0)\n")
    }
    appsCheck(gone, "\(title): Alt-\(key.uppercased()) takes its window away")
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
