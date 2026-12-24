// Popups, menus, resize and scale through Kit's Session (kit(2), radharc(4)): a Kit window with a menu bar opens in Radharc, a menu opens in
// a popup of its own, hears the wheel and the secondary button there, and goes with Escape, a press elsewhere, and its window's closing; a
// resize gives the client a configure, a new size and images of it; at 150% it lays out in logical pixels and draws, and places its
// popups, in device ones. The Session runs on a thread of its own; the checks wait on Radharc's status, its list and its pixels, never on a time.
import IPC
import Kit
import KitPlatform
import Node
import Radharc
import Sys
import VX

/// What the thread with the Session saw at the end of each frame.
enum PopupWorld {
  nonisolated(unsafe) static var namespace: Namespace?
  nonisolated(unsafe) static var frames = 0
  /// Its size in device pixels, which its images have.
  nonisolated(unsafe) static var size = (width: 0, height: 0)
  /// Its open menu's levels, each a popup, and the first one's place, in device pixels.
  nonisolated(unsafe) static var popups = 0
  nonisolated(unsafe) static var scale = 0
  nonisolated(unsafe) static var logical = (width: 0, height: 0)
  nonisolated(unsafe) static var wheels = 0
  nonisolated(unsafe) static var secondaries = 0
  /// Asks the session's thread to close the window, at its next wake.
  nonisolated(unsafe) static var closing = false
  nonisolated(unsafe) static var wake: () -> Void = {}
  nonisolated(unsafe) static var finished = false
}

/// A window with one menu bar, two items in its menu.
final class PopupApp: App {
  var title: String { "popup-test" }
  var actions: [ActionHandler] {
    [ActionHandler(Action("popuptest.one", label: "One")) { _ in }, ActionHandler(Action("popuptest.two", label: "Two")) { _ in }]
  }
  var body: Group {
    VStack(width: .percent(1), height: .percent(1)) {
      MenuBar([MenuSpec("Test", entries: [MenuItem("popuptest.one"), MenuItem("popuptest.two")])])
      Text("popup test")
    }
  }
}

nonisolated(unsafe) let popupSessionEntry: @convention(c) (UInt64) -> Void = { _ in
  do {
    let session = try Session()
    session.appName = "popup-test"
    session.trace = { line in
      if line.utf8.elementsEqual("event wheel".utf8) { PopupWorld.wheels += 1 }
      if line.utf8.elementsEqual("event secondary press".utf8) { PopupWorld.secondaries += 1 }
    }
    do {
      let w = try session.open(PopupApp(), width: 260, height: 200, at: (320, 200))
      session.afterFrame = { w in
        guard let c = w.configuration else { return false }
        let ui = w.runner.ui
        PopupWorld.size = (Int(c.pixelWidth), Int(c.pixelHeight))
        PopupWorld.popups = ui.overlayAreas.count
        PopupWorld.scale = Int(c.scale)
        PopupWorld.logical = (Int(ui.width), Int(ui.height))
        PopupWorld.frames += 1
        return false
      }
      PopupWorld.wake = session.waker
      session.onWake = { if PopupWorld.closing { session.close(w) } }
      session.run()
    }
  } catch let e as LoopError {
    Log.write("athanor: desktop-test: the Session: \(e.description)\n")
  } catch {
    Log.write("athanor: desktop-test: the Session failed\n")
  }
  PopupWorld.finished = true
}

/// The popup lines of Radharc's status: owner, then content x, y, width, height.
func popupLines(_ ns: Namespace) -> [[Int]] {
  var out: [[Int]] = []
  for line in Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A) where line.starts(with: Array("popup ".utf8)) {
    out.append(line.split(separator: 0x20).dropFirst().map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } })
  }
  return out
}

/// The id of the window titled `title` in the list (its first number).
func listedID(_ ns: Namespace, _ title: String) -> UInt32? {
  let want = Array(title.utf8)
  for line in Array((ns.readText("/svc/windows/list") ?? "").utf8).split(separator: 0x0A) {
    guard line.count > want.count, Array(line.suffix(want.count)) == want else { continue }
    return UInt32(line.prefix { $0 >= 0x30 && $0 <= 0x39 }.reduce(0) { $0 * 10 + Int($1) - 0x30 })
  }
  return nil
}

func popupChecks(_ ns: Namespace) {
  PopupWorld.namespace = ns
  check(startThread(popupSessionEntry, 0, pages: 128) != 0, "the Session's thread starts")
  check(untilSlow { PopupWorld.frames > 0 && listedArea(ns, "popup-test") != nil }, "a Kit window opens in Radharc through Session")
  guard let area = listedArea(ns, "popup-test"), let id = listedID(ns, "popup-test"),
    let wch = try? ns.connect("/svc/windows/windows")
  else {
    check(false, "its place and id are listed")
    return
  }
  var windows = RadharcIPC.WindowsClient(channel: wch)
  check(area == [320, 200, 260, 200], "it is listed where it was placed, at its size")
  check(PopupWorld.size == (260, 200), "its images are its configure's size")
  check(popupLines(ns).isEmpty && PopupWorld.popups == 0, "no menu is open, so there is no popup")

  // A click on the menu's title opens the menu, in a popup of its own over its window.
  checkInput(click(ns, area[0] + 14, area[1] + 10), "the pointer clicks the menu's title")
  checkInput(until { popupLines(ns).count == 1 }, "the menu opens in a popup that Radharc lists")
  checkInput(until { PopupWorld.popups == 1 }, "the client holds one popup for its one menu level")
  let a = popupArea(ns, area)
  checkInput(popupLines(ns).first?.first == Int(id) && a.x >= 0 && a.y > 0 && a.width > 0 && a.height > 0,
        "the popup is the window's, below its menu bar")

  // The wheel and the secondary button over the popup come to the window through the popup's own input ring.
  let centre = (area[0] + a.x + a.width / 2, area[1] + a.y + a.height / 2)
  checkInput(pointTo(ns, centre.0, centre.1), "the pointer moves over the popup")
  print("qemu: mouse_wheel down")
  checkInput(until { PopupWorld.wheels >= 1 }, "a wheel notch over the popup reaches its window")
  print("qemu: mouse_right down")
  print("qemu: mouse_right up")
  checkInput(until { PopupWorld.secondaries >= 1 }, "a secondary press over the popup reaches its window")

  // Escape closes the menu, and its popup goes.
  print("qemu: sendkey esc")
  checkInput(until { popupLines(ns).isEmpty && PopupWorld.popups == 0 }, "Escape closes the menu and its popup")

  // A press in another window takes the focus, and the menu closes with it.
  checkInput(click(ns, area[0] + 14, area[1] + 10) && until { popupLines(ns).count == 1 }, "the menu opens again")
  if let other = listedArea(ns, "desktop-test") {
    checkInput(click(ns, other[0] + other[2] / 2, other[1] + other[3] / 2) && until { popupLines(ns).isEmpty && PopupWorld.popups == 0 },
          "a press in another window closes the menu and its popup")
  } else {
    check(false, "the other window is listed")
  }

  // Resize: the client hears a configure with the new size, and has images of it.
  let before = composedPixel(ns, area[0] + 296, area[1] + 226)
  check((try? windows.resize(id: id, width: 300, height: 230)) != nil
          && until { listedArea(ns, "popup-test").map { $0[2] == 300 && $0[3] == 230 } == true },
        "a resize of the window is listed at the new size")
  check(until { PopupWorld.size == (300, 230) }, "the client hears the new size")

  check(until { composedPixel(ns, area[0] + 296, area[1] + 226).map { $0 != before } ?? false }, "the screen shows the window drawn at the new size")

  // Its right edge dragged, the button held: at each step the window is listed at the size it drew, with its frame's border
  // just past it and the desk's side of the old one gone; let go, it stays. Then back.
  if let from = listedArea(ns, "popup-test"), pointTo(ns, from[0] + 302, from[1] + 100) {
    print("qemu: mouse_button 1")
    for step in [40, 80, 20] {
      checkInput(pointTo(ns, from[0] + 302 + step, from[1] + 100), "the edge is dragged")
      checkInput(until { listedArea(ns, "popup-test").map { $0[2] == 300 + step } == true && PopupWorld.size == (300 + step, 230) },
                 "the window takes each size as it is drawn, with the button held")
      // (Away from the pointer, whose shape lies over the border where it is held.)
      let edge = from[0] + 300 + step, row = from[1] + 160
      let bordered = until { pixel(ns, edge + 4, row, is: "2b2618") && pixel(ns, edge + 2, row, is: "d8d4cb") }
      checkInput(bordered, "and its frame's border is painted there")
      if hasInput, !bordered {
        let seen = (-2..<8).map { String(composedPixel(ns, edge + $0, row) ?? 0, radix: 16) }.joined(separator: " ")
        Log.write("athanor: desktop-test: the pixels from 2 before the edge at \(edge), \(row): \(seen)\n")
      }
    }
    print("qemu: mouse_button 0")
    checkInput(until { listedArea(ns, "popup-test").map { $0[2] == 320 } == true }, "let go, it has the last size")
    check((try? windows.resize(id: id, width: 300, height: 230)) != nil && until { PopupWorld.size == (300, 230) }, "the window is put back")
  } else {
    checkInput(false, "the pointer reaches the window's edge")
  }

  // At 150%: the window hears the scale, lays out at its logical size and draws at its device one, and its menu's popup is given to
  // Radharc in device pixels, half as large again as at 100%.
  let width100 = a.width, height100 = a.height
  if var ctl = try? ns.open("/svc/windows/ctl") {
    check((try? ctl.writeText("scale 150\n")) != nil, "ctl sets the UI scale to 150% for the Kit window")
    check(until { PopupWorld.scale == 180 }, "the Kit window hears its scale, 180 of 120")
    check(until { PopupWorld.logical == (300, 230) && PopupWorld.size == (450, 345) },
          "it lays out at 300 by 230 logical pixels and draws at 450 by 345")
    // (The other windows are half as large again too, and this one's title may lie under one: it is raised first.)
    try? windows.top(id: id)
    if let at = listedArea(ns, "popup-test"), until({ statusNumbers(ns, "focused").first == Int(id) }) {
      let framesBefore = PopupWorld.frames
      let opened = click(ns, at[0] + 21, at[1] + 15) && until { popupLines(ns).count == 1 && PopupWorld.popups == 1 }
      if !opened, hasInput {
        Log.write("athanor: desktop-test: at 150%: window \(at[0]) \(at[1]) \(at[2]) \(at[3]), pointer \(statusNumbers(ns, "pointer").first ?? -1) \(statusNumbers(ns, "pointer").last ?? -1), popups \(popupLines(ns).count) held \(PopupWorld.popups), frames \(framesBefore) to \(PopupWorld.frames), focused \(statusNumbers(ns, "focused").first ?? -1) id \(id)\n")
      }
      checkInput(opened, "at 150% the menu opens in its popup")
      let s = popupArea(ns, at)
      checkInput(abs(s.width - width100 * 3 / 2) <= 4 && abs(s.height - height100 * 3 / 2) <= 4,
            "the popup is the menu's area in device pixels at 150%")
      checkInput(abs(s.x - a.x * 3 / 2) <= 4 && abs(s.y - a.y * 3 / 2) <= 4, "Radharc places the popup where the client asked, in device pixels")
      print("qemu: sendkey esc")
      checkInput(until { popupLines(ns).isEmpty && PopupWorld.popups == 0 }, "Escape closes the menu at 150%")
    } else {
      check(false, "the window is listed and raised at 150%")
    }
    check((try? ctl.writeText("scale 100\n")) != nil && until { PopupWorld.scale == 120 && PopupWorld.size == (300, 230) },
          "at 100% again, the window draws at 300 by 230")
  } else {
    check(false, "the windows ctl opens")
  }

  // A menu open when its window goes: the popup goes with it.
  checkInput(click(ns, area[0] + 14, area[1] + 10) && until { popupLines(ns).count == 1 }, "the menu opens once more")
  PopupWorld.closing = true
  PopupWorld.wake()
  check(until { PopupWorld.finished }, "the session ends with its last window")
  check(until { listedArea(ns, "popup-test") == nil && popupLines(ns).isEmpty }, "closing a window removes it and its popups")
  _ = consume windows
}

/// The one popup's place in a window's content at `window` (x, y, ...), and its size.
func popupArea(_ ns: Namespace, _ window: [Int]) -> (x: Int, y: Int, width: Int, height: Int) {
  guard let p = popupLines(ns).first, p.count == 5, window.count >= 2 else { return (0, 0, 0, 0) }
  return (p[1] - window[0], p[2] - window[1], p[3], p[4])
}

/// Moves the pointer to (x, y): whether it got there.
func pointTo(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  guard hasInput else { return false }
  let p = statusNumbers(ns, "pointer")
  guard p.count == 2 else { return false }
  if p == [x, y] { return true }
  print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
  return until { statusNumbers(ns, "pointer") == [x, y] }
}
