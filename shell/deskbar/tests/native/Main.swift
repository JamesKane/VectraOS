// SPDX-License-Identifier: BSD-3-Clause

// deskbar-test (boot-deskbar): Deskbar on the desktop (D114). Its panel
// shows and gives Radharc the clock's place; the launcher lists an app
// (minimal, `app Minimal`) and starts it, and Deskbar lists it running
// until its window closes, though its manifest marks it a `test`, so the
// menu doesn't list it. The panel sits flush in the screen's top right
// corner, and its menu, opened by a click, is wholly left of it. With no input the desktop goes idle: Deskbar
// closes /proc/cpu and its loop doesn't wake at all; a key makes it active
// again, and the CPU gauge reads. minimal's manifest names an icon of bootfs's, which its row has. Gauges turned off in Settings close the
// CPU file.

import IPC
import Node
import Radharc
import Settings
import Sys
import VX
import VectraOSLibc

/// Deskbar's status lines.
func status(_ ns: Namespace) -> [String] {
  (ns.readText("/svc/deskbar/status") ?? "").split(separator: "\n").map(String.init)
}

func says(_ ns: Namespace, _ line: String) -> Bool { status(ns).contains(line) }

/// A status line's numbers after `word` (and any words between).
func numbers(_ ns: Namespace, _ word: String) -> [Int] {
  (status(ns).first { $0.hasPrefix(word + " ") } ?? "").split(separator: " ").compactMap { Int($0) }
}

func click(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  let p = (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").first { $0.hasPrefix("pointer ") }
    .map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } } ?? []
  guard p.count == 2 else { return false }
  print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
  guard within(10, { (ns.readText("/svc/windows/status") ?? "").contains("pointer \(x) \(y)\n") }) else { return false }
  print("qemu: mouse_button 1")
  sleep(until: Clock.monotonic() + 100_000_000)
  print("qemu: mouse_button 0")
  return true
}

func line(_ ns: Namespace, _ word: String) -> [String]? {
  status(ns).first { $0.hasPrefix(word + " ") }.map { $0.split(separator: " ").map(String.init) }
}

@main struct DeskbarTest {
  static func main() {
    guard let ns = processNamespace() else {
      print("deskbar-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    check(within(60) { says(ns, "ready") && line(ns, "clock") != nil }, "Deskbar shows its panel and places its clock")
    if let c = line(ns, "clock"), c.count == 6 {
      check((Int(c[3]) ?? 0) > 0 && (Int(c[4]) ?? 0) > 0 && c[5] == "24", "the clock's place has a size, in 24 hours")
    }
    let radharc = { (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").map(String.init) }
    check(within(10) { radharc().contains { $0.hasPrefix("clocks 1 ") } }, "Radharc draws one clock")
    check((ns.readText("/svc/launcher/apps") ?? "") == "minimal\tMinimal\tstopped\ttest\t\t/lib/icons/guide.icon\n",
          "the launcher lists minimal as a test, stopped, with its icon file")
    check(within(10) { says(ns, "apps 1") }, "Deskbar reads the launcher's apps")
    check(says(ns, "menu 0"), "its menu doesn't list a test")
    // Flush in the corner.
    check(within(10) { numbers(ns, "panel").count == 4 && numbers(ns, "screen").count == 2 }, "Deskbar says where its panel is")
    let screen = numbers(ns, "screen")
    check(within(10) { numbers(ns, "panel").count == 4 && numbers(ns, "panel")[1] == 0 }, "the panel is at the screen's top")
    let panel = numbers(ns, "panel")
    if panel.count == 4 && screen.count == 2 {
      check(panel[0] + panel[2] == screen[0], "the panel is flush in the top right corner")
      // A click on its first row opens the menu: beside the panel, not over it.
      check(click(ns, panel[0] + 40, 12), "the pointer goes to the VectraOS row")
      check(within(10) { numbers(ns, "menu open").count == 4 }, "a click opens the menu")
      let m = numbers(ns, "menu open")
      if m.count == 4 { check(m[0] + m[2] <= panel[0] && m[2] > 0, "the menu is outside the panel's frame, at its left") }
      print("qemu: sendkey esc")
      check(within(10) { numbers(ns, "menu open").isEmpty }, "Escape closes it")
    }

    // Nobody at the desktop: idle, and the CPU file closed.
    check(within(40) { says(ns, "desktop idle") && says(ns, "cpu closed") },
          "with no input the desktop goes idle and Deskbar closes /proc/cpu")

    // Someone comes: active, the CPU file open, its gauge read.
    print("qemu: sendkey shift")
    check(within(15) { says(ns, "desktop active") && says(ns, "cpu open") }, "a key makes the desktop active and opens /proc/cpu")
    check(within(15) { line(ns, "gauge Processor").map { $0.count == 3 && $0[2].hasSuffix("%") } ?? false },
          "the CPU gauge reads a percentage")
    check(status(ns).contains { $0.hasPrefix("gauge Frame delay ") }, "the pacing gauge is shown")

    // An app started: listed running while its window is open.
    if var ctl = try? ns.open("/svc/launcher/ctl") { _ = try? ctl.writeText("start minimal") }
    check(within(30) { says(ns, "running minimal 1") }, "minimal, started, is listed running with its window")
    check(says(ns, "icon minimal own"), "its row has the icon its manifest names, read from bootfs's lib/icons")
    check((ns.readText("/svc/launcher/apps") ?? "").hasPrefix("minimal\tMinimal\trunning\t"), "the launcher says it runs")
    let id = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n")
      .first { $0.hasSuffix(" minimal") }.flatMap { $0.split(separator: " ").first.flatMap { UInt32($0) } }
    if let id, let wch = try? ns.connect("/svc/windows/windows") {
      var windows = RadharcIPC.WindowsClient(channel: wch)
      _ = try? windows.close(id: id)
      check(within(20) { !status(ns).contains { $0.hasPrefix("running minimal") } }, "closed, it's gone from Deskbar")
    } else {
      check(false, "minimal's window in the list")
    }

    // The gauges off: the CPU file closed.
    check(Settings.set(Settings.gauges, .bool(false), ns), "Deskbar:Gauges set off")
    check(within(15) { says(ns, "gauges off") && says(ns, "cpu closed") && line(ns, "gauge Processor") == nil },
          "with the gauges off, Deskbar closes /proc/cpu and shows none")
    _ = Settings.set(Settings.gauges, .bool(true), ns)

    print(failures == 0 ? "deskbar-test: all passed" : "deskbar-test: \(failures) FAILED")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
