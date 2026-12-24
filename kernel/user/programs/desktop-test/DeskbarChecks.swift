// [BM] The panel in the apps mode (deskbar(4)): its VectraOS menu opened by a click, in a popup beside the panel, outside its window, with
// its rows; the notices drawer closed and opened again from the menu's Drawer row and drawn; and the capture lamp, lit while this program
// holds `capture` and dark once it lets go. Places come from Deskbar's `status` and Radharc's list, pixels from complete frames, read at
// every other pixel (a menu's thin text falls between the samples of a sparser grid).
import IPC
import Node
import Radharc
import Settings
import Sys
import Themes
import VX

/// A line of Deskbar's status that starts with `word` and a space: its first four numbers (a place on the screen) and what follows
/// them (an item's label), as bytes.
struct DeskbarRow {
  var place: [Int] = []
  var label: [UInt8] = []
  var centre: (Int, Int) { place.count == 4 ? (place[0] + place[2] / 2, place[1] + place[3] / 2) : (0, 0) }
}

func deskbarRows(_ ns: Namespace, _ word: StaticString) -> [DeskbarRow] {
  var want: [UInt8] = []
  for i in 0..<word.utf8CodeUnitCount { want.append(word.utf8Start[i]) }
  want.append(0x20)
  var out: [DeskbarRow] = []
  for line in Array((ns.readText("/svc/deskbar/status") ?? "").utf8).split(separator: 0x0A) where line.starts(with: want) {
    var row = DeskbarRow()
    var i = line.startIndex + want.count
    while row.place.count < 4 && i < line.endIndex {
      var v = 0, digits = 0, negative = false
      if line[i] == 0x2D { negative = true; i += 1 }
      while i < line.endIndex && line[i] >= 0x30 && line[i] <= 0x39 { v = v * 10 + Int(line[i] - 0x30); digits += 1; i += 1 }
      if digits == 0 { break }
      row.place.append(negative ? -v : v)
      if i < line.endIndex && line[i] == 0x20 { i += 1 }
    }
    row.label = Array(line[i...])
    out.append(row)
  }
  return out
}

/// The popups of the window `id`, as Radharc lists them.
func popups(_ ns: Namespace, of id: UInt32) -> [[Int]] { popupLines(ns).filter { $0.count == 5 && $0[0] == Int(id) } }

/// A click on the menu's name, and its rows once it is open: in Deskbar's status, and in a popup that Radharc has. (Deskbar says its rows
/// first, and a click where the menu isn't yet falls on what is beneath.)
func openDeskbarMenu(_ ns: Namespace, _ name: DeskbarRow, of bar: UInt32, again: Bool) -> [DeskbarRow] {
  let (x, y) = name.centre
  appsCheck(clickAt(ns, x, y), again ? "the pointer clicks Deskbar's VectraOS again" : "the pointer clicks Deskbar's VectraOS")
  appsCheck(until { !deskbarRows(ns, "item").isEmpty && !popups(ns, of: bar).isEmpty }, again ? "Deskbar: its menu opens again" : "Deskbar: its menu opens")
  return deskbarRows(ns, "item")
}

/// Whether `label` is `name`, byte for byte.
func isLabel(_ label: [UInt8], _ name: StaticString) -> Bool {
  guard label.count == name.utf8CodeUnitCount else { return false }
  for i in 0..<label.count where label[i] != name.utf8Start[i] { return false }
  return true
}

/// Numbers as words, for a failure's line.
func numbers(_ v: [Int]) -> String {
  var out = ""
  for (i, n) in v.enumerated() { out += i == 0 ? "\(n)" : " \(n)" }
  return out
}

/// How many samples of `pixels` are `colour`.
func count(_ pixels: [UInt32], _ colour: UInt32) -> Int {
  var n = 0
  for p in pixels where p == colour { n += 1 }
  return n
}

func deskbarChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient) {
  guard let panel = deskbarRows(ns, "panel").first, panel.place.count == 4, let name = deskbarRows(ns, "button").first,
    let bar = entry(&windows, "Deskbar")
  else {
    appsCheck(false, "Deskbar: its status says where its panel and its menu's name are")
    return
  }
  // The panel's height follows its slips and lamp, so the status and the list agree once a resize has been taken; wait for that.
  var said = panel.place, listed = [Int(bar.area.x), Int(bar.area.y), Int(bar.area.width), Int(bar.area.height)]
  let agree = until {
    said = deskbarRows(ns, "panel").first?.place ?? said
    if let b = entry(&windows, "Deskbar") { listed = [Int(b.area.x), Int(b.area.y), Int(b.area.width), Int(b.area.height)] }
    return said == listed
  }
  appsCheck(agree, "Deskbar: its status has the panel where Radharc lists it (\(numbers(said)) and \(numbers(listed)))")

  // The VectraOS menu, by a click on its name: a popup of the panel's, beside it at its left, outside the panel's window.
  let items = openDeskbarMenu(ns, name, of: bar.id, again: false)
  let shown = popups(ns, of: bar.id)
  appsCheck(shown.count >= 1, "Deskbar: the menu is in a popup of the panel's (\(shown.count))")
  if let p = shown.first {
    // (A popup has two pixels' room round its menu for an outline, so it reaches as far into the panel.)
    appsCheck(p[1] < panel.place[0] && p[1] + p[3] <= panel.place[0] + 4,
              "Deskbar: the popup is beside the panel at its left, outside its window (popup \(numbers(p)), panel \(numbers(panel.place)))")
    let inside = items.allSatisfy { $0.place.count == 4 && $0.place[0] >= p[1] && $0.place[0] + $0.place[2] <= p[1] + p[3] + 1 }
    appsCheck(inside, "Deskbar: the menu's rows are in its popup")
    let seen = framesNow(ns)
    if let grid = contentGrid(ns, RadharcIPC.Area(x: Int32(p[1]), y: Int32(p[2]), width: Int32(p[3]), height: Int32(p[4])), cols: p[3] / 2,
                                rows: p[4] / 2, after: seen) {
      let l = look(grid)
      appsCheck(l.ink >= 2 && l.colours >= 2, "Deskbar: the popup's pixels show the menu (\(l.ink) of \(l.samples) samples are ink)")
    } else {
      appsCheck(false, "Deskbar: the popup's pixels are read from one complete frame")
    }
  }
  func has(_ label: StaticString, _ rows: [DeskbarRow]) -> Bool { rows.contains { isLabel($0.label, label) } }
  appsCheck(has("Drawer", items) && has("Lock", items) && has("Restart", items) && has("Shut down", items),
            "Deskbar: the menu has Drawer, Lock, Restart and Shut down")
  appsCheck(has("Recent documents", items) && has("Recent folders", items) && has("Recent applications", items),
            "Deskbar: the menu has the Recent submenus")
  appsCheck(items.count >= 9, "Deskbar: the menu lists its rows and the apps (\(items.count))")

  // Drawer: the row writes `drawer` to notices' ctl, which closes the drawer that is open, and opens it again the next time.
  func drawerOpen() -> Bool { holds(ns.readText("/svc/notices/status") ?? "", "\ndrawer open\n") }
  let wasOpen = drawerOpen()
  if let row = items.first(where: { isLabel($0.label, "Drawer") }) {
    let (x, y) = row.centre
    appsCheck(clickAt(ns, x, y), "the pointer clicks the menu's Drawer")
    appsCheck(until { deskbarRows(ns, "item").isEmpty && popups(ns, of: bar.id).isEmpty },
              "Deskbar: choosing a row closes the menu and its popup")
    appsCheck(until { drawerOpen() != wasOpen && (entry(&windows, "Drawer") != nil) != wasOpen }, "Notices: the Drawer row turns the drawer over")
  }
  if !drawerOpen(), let again = openDeskbarMenu(ns, name, of: bar.id, again: true).first(where: { isLabel($0.label, "Drawer") }) {
    let (x, y) = again.centre
    appsCheck(clickAt(ns, x, y), "the pointer clicks the menu's Drawer again")
  }
  appsCheck(until { drawerOpen() && entry(&windows, "Drawer") != nil }, "Notices: the drawer opens from the menu, a window of its own")
  if let d = entry(&windows, "Drawer") {
    try? windows.top(id: d.id)
    appsCheck(until { entry(&windows, "Drawer")?.focused == true }, "Notices: the drawer raised to the top")
    let seen = framesNow(ns)
    if let now = entry(&windows, "Drawer"), let grid = contentGrid(ns, now.area, cols: Int(now.area.width) / 2, rows: Int(now.area.height) / 2, after: seen) {
      let l = look(grid)
      appsCheck(l.ink >= 2 && l.colours >= 2 && l.ground != 0, "Notices: the drawer shows its contents (\(l.ink) of \(l.samples) samples are ink)")
    } else {
      appsCheck(false, "Notices: the drawer's pixels are read from one complete frame")
    }
  }
  lampChecks(ns, &windows)
}

/// The capture lamp: this program holds `capture` (its grant recorded first, so no prompt asks), and the panel shows the lamp, in the
/// theme's alert colour, until it lets go.
func lampChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient) {
  // Of the theme in force, which the panel is drawn in.
  let theme = (try? Loop())?.theme()
  appsCheck(theme != nil, "the theme in force is read from Radharc")
  let alert = (theme ?? .base).color("alert") & 0xFF_FFFF
  // The panel, every other pixel, from complete frames: the first that `judge` accepts (the panel's client draws after its window
  // grows or shrinks, so the frame that shows the change may come later).
  func panelPixels(_ judge: ([UInt32]) -> Bool) -> [UInt32]? {
    guard let bar = entry(&windows, "Deskbar") else { return nil }
    return frameUntil(ns, bar.area, cols: Int(bar.area.width) / 2, rows: Int(bar.area.height) / 2, after: framesNow(ns), judge)
  }
  let dark = panelPixels { _ in true }
  let height = entry(&windows, "Deskbar").map { Int($0.area.height) } ?? 0
  appsCheck(statusNumbers(ns, "capture").first == 0 && !holds(ns.readText("/svc/deskbar/status") ?? "", "\ncapturing "),
            "no program holds capture before the lamp's checks, and the lamp is dark")
  appsCheck(Grants.record("desktop-test", "capture", true, ns), "the capture grant is recorded for the test")
  guard let cap = try? ns.connect("/svc/windows/capture") else {
    appsCheck(false, "a capture session opens")
    return
  }
  var holder = RadharcIPC.CaptureClient(channel: cap)
  appsCheck(until { statusNumbers(ns, "capture").first == 1 }, "Radharc counts this program as capture's one holder")
  appsCheck(until { holds(ns.readText("/svc/deskbar/status") ?? "", "\ncapturing desktop-test\n") }, "Deskbar: the lamp names the holder")
  appsCheck(until { (entry(&windows, "Deskbar").map { Int($0.area.height) } ?? 0) > height }, "Deskbar: the panel grows a row for the lamp")
  let before = dark.map { count($0, alert) } ?? -1
  let lit = panelPixels { count($0, alert) > before }
  let during = lit.map { count($0, alert) } ?? -1
  appsCheck(dark != nil && lit != nil && during > before, "Deskbar: the lamp is lit in the alert colour (\(during) samples, \(before) before)")
  _ = (try? holder.outputs())
  _ = consume holder
  appsCheck(until { statusNumbers(ns, "capture").first == 0 }, "Radharc has no capture holder once the session ends")
  appsCheck(until { !holds(ns.readText("/svc/deskbar/status") ?? "", "\ncapturing ") }, "Deskbar: the lamp goes dark")
  appsCheck(until { (entry(&windows, "Deskbar").map { Int($0.area.height) } ?? 0) == height }, "Deskbar: the panel loses the lamp's row")
  let after = panelPixels { count($0, alert) < during }.map { count($0, alert) } ?? -1
  appsCheck(after >= 0 && after < during, "Deskbar: the lamp's colour is gone from the panel (\(after) samples)")
}
