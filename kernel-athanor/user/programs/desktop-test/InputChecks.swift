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
  // Keys to the focused window: vt echoes what is typed, and its pixels change.
  if let vt = entry(&windows, "vt") {
    try? windows.top(id: vt.id)
    appsCheck(until { entry(&windows, "vt")?.focused == true }, "vt: focused once raised")
    let strip = RadharcIPC.Area(x: vt.area.x, y: vt.area.y, width: 320, height: 64)
    let before = settledGrid(ns, strip, cols: 40, rows: 8)
    print("qemu: sendkey a t h a n o r minus t y p e d")
    let typed = until { (settledGrid(ns, strip, cols: 40, rows: 8).map { $0 != (before ?? []) }) == true }
    appsCheck(typed, "vt: typing changes its pixels")
  }
  // The shortcuts the apps define: Ctrl-W closes Preferences, Ctrl-Q quits About and Inspector. The window leaves the list.
  for (title, key) in [("Keyboard", "w"), ("About VectraOS", "q"), ("Inspector", "q")] {
    guard let e = entry(&windows, title) else { continue }
    try? windows.top(id: e.id)
    appsCheck(until { entry(&windows, title)?.focused == true }, "\(title): focused once raised")
    chord("ctrl", key)
    appsCheck(until { entry(&windows, title) == nil }, "\(title): Ctrl-\(key.uppercased()) takes its window away")
  }
}
