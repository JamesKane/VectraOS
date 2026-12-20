// Popups, menus and resize through Kit's Session (kit(2), radharc(4)): a Kit window with a menu bar opens in Radharc, a menu opens in a popup
// of its own and goes with Escape, a press elsewhere, and its window's closing, and a resize gives the client a configure, a new size and
// images of it. The Session runs on a thread of its own; the checks wait on Radharc's status, its list and its pixels, never on a time.
import IPC
import Kit
import KitPlatform
import Node
import Radharc
import Sys

/// The window the Session thread holds, and what it saw at the end of each frame.
enum PopupWorld {
  nonisolated(unsafe) static var namespace: Namespace?
  nonisolated(unsafe) static var session: Session?
  nonisolated(unsafe) static var window: KitWindow?
  nonisolated(unsafe) static var frames = 0
  nonisolated(unsafe) static var size = (width: 0, height: 0)
  nonisolated(unsafe) static var buffer = (width: 0, height: 0)
  nonisolated(unsafe) static var reallocations = 0
  nonisolated(unsafe) static var popups = 0
  nonisolated(unsafe) static var area = (x: 0, y: 0, width: 0, height: 0)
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
  if let ns = PopupWorld.namespace, let session = try? Session() {
    session.appName = "popup-test"
    if let w = try? session.open(ns, PopupApp(), width: 260, height: 200, at: (320, 200)) {
      PopupWorld.session = session
      PopupWorld.window = w
      session.afterFrame = {
        PopupWorld.size = w.size
        PopupWorld.buffer = w.bufferSize
        PopupWorld.reallocations = w.reallocations
        PopupWorld.popups = w.popupCount
        if let a = w.popupAreas.first { PopupWorld.area = a }
        PopupWorld.frames += 1
        return false
      }
      session.run()
    }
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
  check(until { PopupWorld.frames > 0 && listedArea(ns, "popup-test") != nil }, "a Kit window opens in Radharc through Session")
  guard let area = listedArea(ns, "popup-test"), let id = listedID(ns, "popup-test"),
    let wch = try? ns.connect("/svc/windows/windows"), let wsession = try? IPCSession.attach(to: wch)
  else {
    check(false, "its place and id are listed")
    return
  }
  var windows = RadharcIPC.WindowsClient(session: wsession)
  check(area == [320, 200, 260, 200], "it is listed where it was placed, at its size")
  check(PopupWorld.size == (260, 200) && PopupWorld.buffer == (260, 200), "its images are its configure's size")
  check(popupLines(ns).isEmpty && PopupWorld.popups == 0, "no menu is open, so there is no popup")

  // A click on the menu's title opens the menu, in a popup of its own over its window.
  check(click(ns, area[0] + 14, area[1] + 10), "the pointer clicks the menu's title")
  check(until { popupLines(ns).count == 1 }, "the menu opens in a popup that Radharc lists")
  check(until { PopupWorld.popups == 1 }, "the client holds one popup for its one menu level")
  let a = PopupWorld.area
  check(popupLines(ns) == [[Int(id), area[0] + a.x, area[1] + a.y, a.width, a.height]] && a.width > 0 && a.height > 0,
        "the popup is the menu's area over its window's content")

  // Escape closes the menu, and its popup goes.
  print("qemu: sendkey esc")
  check(until { popupLines(ns).isEmpty && PopupWorld.popups == 0 }, "Escape closes the menu and its popup")

  // A press in another window takes the focus, and the menu closes with it.
  check(click(ns, area[0] + 14, area[1] + 10) && until { popupLines(ns).count == 1 }, "the menu opens again")
  if let other = listedArea(ns, "desktop-test") {
    check(click(ns, other[0] + other[2] / 2, other[1] + other[3] / 2) && until { popupLines(ns).isEmpty && PopupWorld.popups == 0 },
          "a press in another window closes the menu and its popup")
  } else {
    check(false, "the other window is listed")
  }

  // Resize: the client hears a configure with the new size, and has images of it.
  let before = composedPixel(ns, area[0] + 296, area[1] + 226)
  let reallocations = PopupWorld.reallocations
  check((try? windows.resize(id: id, width: 300, height: 230)) != nil
          && until { listedArea(ns, "popup-test").map { $0[2] == 300 && $0[3] == 230 } == true },
        "a resize of the window is listed at the new size")
  check(until { PopupWorld.size == (300, 230) }, "the client hears the new size")
  check(until { PopupWorld.buffer == (300, 230) && PopupWorld.reallocations == reallocations + 1 }, "its images are made again at the new size")
  check(until { composedPixel(ns, area[0] + 296, area[1] + 226).map { $0 != before } ?? false }, "the screen shows the window drawn at the new size")

  // A menu open when its window goes: the popup goes with it.
  check(click(ns, area[0] + 14, area[1] + 10) && until { popupLines(ns).count == 1 }, "the menu opens once more")
  if let session = PopupWorld.session, let window = PopupWorld.window {
    session.deliver { session.close(window) }
  }
  check(until { PopupWorld.finished }, "the session ends with its last window")
  check(until { listedArea(ns, "popup-test") == nil && popupLines(ns).isEmpty }, "closing a window removes it and its popups")
  _ = consume windows
}
