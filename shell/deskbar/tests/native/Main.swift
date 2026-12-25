// SPDX-License-Identifier: BSD-3-Clause

// deskbar-test (boot-deskbar): Deskbar on the desktop (D114). Its panel
// shows and gives Radharc the clock's place; the launcher lists an app
// (minimal, `app Minimal`) and starts it, and Deskbar lists it running
// until its window closes, though its manifest marks it a `test`, so the
// menu doesn't list it. The panel sits flush in the screen's top right
// corner, and its menu, opened by a click, is wholly left of it. With no input the desktop goes idle: Deskbar
// takes no more readings; a key makes it active
// again, and the CPU gauge reads. minimal's manifest names an icon of bootfs's, which its row has. Gauges turned off in Settings are not read.
// Shut down and Restart, from the menu, ask the windows to close
// one at a time, wait for one that doesn't (this test's own), and can be
// cancelled or gone on with; its Deskbar isn't given the launcher's
// `machine` tree, so the machine refuses, which Deskbar says.

import IPC
import Node
import Radharc
import Settings
import Sys
import VX

/// Whether `text` has `part` in it.
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  return (0...(t.count - p.count)).contains { t[$0..<$0 + p.count].elementsEqual(p) }
}

func says(_ ns: Namespace, _ line: String) -> Bool { status(ns).contains(line) }

func click(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  let p = (ns.readText("/svc/windows/status") ?? "").split(separator: "\n").first { $0.hasPrefix("pointer ") }
    .map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } } ?? []
  guard p.count == 2 else { return false }
  print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
  guard within(10, { holds(ns.readText("/svc/windows/status") ?? "", "pointer \(x) \(y)\n") }) else { return false }
  print("qemu: mouse_button 1")
  sleep(until: Clock.monotonic() + 100_000_000)
  print("qemu: mouse_button 0")
  return true
}

func line(_ ns: Namespace, _ word: String) -> [String]? {
  status(ns).first { $0.hasPrefix(word + " ") }.map { $0.split(separator: " ").map(String.init) }
}

/// The composed pixel at (x, y), as Radharc's `pixel` reads it.
func composed(_ ns: Namespace, _ x: Int, _ y: Int) -> String? {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil else { return nil }
  return try? p.readText()
}

/// The windows in Radharc's list titled `title`: id, x, y, width, height.
func listed(_ ns: Namespace, _ title: String) -> [Int]? {
  let l = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").first { $0.hasSuffix(" " + title) }
  guard let n = l?.split(separator: " ").prefix(5).compactMap({ Int($0) }), n.count == 5 else { return nil }
  return n
}

/// Chooses the VectraOS menu's item `up` from its end.
func choose(_ ns: Namespace, _ panel: [Int], up: Int) {
  check(click(ns, panel[0] + 40, 12) && within(10, { numbers(ns, "menu open").count == 4 }), "the menu opens")
  for _ in 0..<up { print("qemu: sendkey up") }
  print("qemu: sendkey ret")
}

/// A click on the answer at the left, or the right, of the alert in the
/// panel titled `title`, once it has settled at its size.
func answer(_ ns: Namespace, _ title: String, left: Bool) -> Bool {
  var last: [Int] = []
  guard within(10, {
    last = listed(ns, title) ?? []
    return last.count == 5 && says(ns, "asking \(last[3]) \(last[4])")
  }) else { return false }
  return click(ns, left ? last[1] + 50 : last[1] + last[3] - 45, last[2] + last[4] - 24)
}

/// Shut down and Restart, with minimal, which closes when asked, and a
/// window of this test's, which doesn't.
func ending(_ ns: Namespace, panel: [Int]) {
  guard var loop = try? Loop(), let first = try? loop.openWindow("holdout", width: 300, height: 120),
    within(10, { listed(ns, "holdout") != nil }), let id = listed(ns, "holdout")?.first
  else { return check(false, "this test's window opens") }
  if var ctl = try? ns.open("/svc/launcher/ctl") { _ = try? ctl.writeText("start minimal") }
  check(within(30) { says(ns, "running minimal 1") }, "minimal runs beside it")
  guard let other = listed(ns, "minimal")?.first else { return check(false, "minimal's id") }

  choose(ns, panel, up: 1)
  // minimal, opened last, is asked first, and goes; the test's stays.
  check(within(20) { says(ns, "ending shutdown waiting \(id)") }, "Shut down waits for the window that stays open")
  check(listed(ns, "minimal")?.first != other, "the one above it was asked first, and closed")
  check(within(10) { listed(ns, "Shut down") != nil }, "Deskbar shows what it waits for")
  check(answer(ns, "Shut down", left: false), "Cancel is clicked")
  check(within(10) { line(ns, "ending") == nil && listed(ns, "Shut down") == nil }, "and it is over")
  check(listed(ns, "holdout")?.first == id, "the window is still open")

  // Once the window goes, the machine is asked, and refuses here.
  choose(ns, panel, up: 2)
  check(within(20) { says(ns, "ending restart waiting \(id)") }, "Restart waits for it too")
  loop.closeWindow(first)
  check(within(20) { says(ns, "ending restart refused") }, "with no window left the machine is asked to restart")
  check(answer(ns, "Restart", left: false), "the refusal is closed")
  check(within(10) { line(ns, "ending") == nil && listed(ns, "Restart") == nil }, "and it is over")

  // Restart now doesn't wait.
  guard let second = try? loop.openWindow("holdout", width: 300, height: 120), within(10, { listed(ns, "holdout") != nil })
  else { return check(false, "this test's window opens again") }
  choose(ns, panel, up: 2)
  check(within(20) { line(ns, "ending")?.contains("waiting") == true }, "Restart waits again")
  check(answer(ns, "Restart", left: true), "Restart now is clicked")
  check(within(20) { says(ns, "ending restart refused") }, "and the machine is asked with the window still open")
  check(listed(ns, "holdout") != nil, "which it is")
  loop.closeWindow(second)
  check(answer(ns, "Restart", left: false), "the refusal is closed again")
  check(within(10) { line(ns, "ending") == nil }, "and it is over")
}

/// A window that presents a frame at every vblank, and `threads` more that compute, until `stop`.
final class Busy: Sendable {
  let stopped = Locked(false)
  let presented = Locked(0)

  init(threads: Int) {
    _ = try? Thread.spawn { [self] in draw() }.release()
    for _ in 0..<threads {
      _ = try? Thread.spawn { [self] in
        while !stopped.withLock({ $0 }) {}
      }.release()
    }
  }

  func stop() { stopped.withLock { $0 = true } }

  func draw() {
    guard var loop = try? Loop(), let w = try? loop.openWindow("Busy", width: 240, height: 160) else { return }
    var config: Configure?, colour: UInt32 = 0x20_4060
    while !stopped.withLock({ $0 }) {
      loop.requestFrame(w)
      for e in loop.wait(until: Deadline(ns: Deadline.now.ns &+ 25_000_000)) where e.window == w {
        if case .configure(let c) = e.payload { config = c }
      }
      guard let config, let s = loop.cpuSurface(w) else { continue }
      colour = (colour &+ 0x01_0305) & 0xFF_FFFF
      let words = unsafe s.pixels.bindMemory(to: UInt32.self)
      for i in words.indices { unsafe words[i] = colour }
      if (try? loop.present(w, s, configSeq: config.configSeq)) != nil { presented.withLock { $0 += 1 } }
    }
    loop.closeWindow(w)
  }
}

/// Opens Deskbar's menu and closes it, `times` over: each time its rows are there, and show in its popup.
func openAndClose(_ ns: Namespace, _ times: Int, at x: Int, _ when: String) {
  var bad = 0, late = 0
  for n in 1...times {
    guard click(ns, x, 12), within(10, { popups(ns).count == 1 && !numbers(ns, "menu open").isEmpty }) else {
      Log.error("deskbar-test: \(when): menu \(n) didn't open")
      bad += 1
      print("qemu: sendkey esc")
      _ = within(10) { popups(ns).isEmpty }
      continue
    }
    if emptyRows(ns).map({ !$0.isEmpty }) ?? true { late += 1 }
    if !within(5, { emptyRows(ns).map { $0.isEmpty } ?? false }) {
      bad += 1
      print("deskbar-test: \(when): menu \(n): popups \(popups(ns).count), rows \(status(ns).filter { $0.hasPrefix("item ") }.count), without pixels \((emptyRows(ns) ?? []).count)")
      for l in status(ns) { print("deskbar-test: status: " + l) }
      for l in (ns.readText("/svc/windows/status") ?? "").split(separator: "\n") { print("deskbar-test: radharc: " + String(l)) }
    }
    print("qemu: sendkey esc")
    if !within(10, { popups(ns).isEmpty && numbers(ns, "menu open").isEmpty }) { bad += 1 }
  }
  print("deskbar-test: \(when): \(times) menus, \(late) not drawn at the first look")
  check(bad == 0, "\(when), the menu opened \(times) times shows its rows each time (\(bad) didn't)")
}

@main struct DeskbarTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("deskbar-test: FAILED: no namespace")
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
      check(within(10) { popups(ns).count == 1 }, "the menu's first level is a popup of its own")
      print("qemu: sendkey esc")
      check(within(10) { numbers(ns, "menu open").isEmpty }, "Escape closes it")
      check(within(10) { popups(ns).isEmpty }, "and its popup goes")

      // A cascaded menu is a popup for each of its levels (D200), and its keys are Be's: Down four times selects Recent
      // documents, Right opens its submenu, Left closes it, Escape closes the rest.
      check(click(ns, panel[0] + 40, 12), "the pointer goes to the VectraOS row again")
      check(within(10) { numbers(ns, "menu open").count == 4 && popups(ns).count == 1 }, "a click opens the menu again")
      for _ in 0..<4 { print("qemu: sendkey down") }
      print("qemu: sendkey right")
      check(within(10) { popups(ns).count == 2 }, "Right opens the selected item's submenu in a popup of its own")
      let levels = popups(ns)
      if levels.count == 2, levels[0].count == 5, levels[1].count == 5 {
        let (a, b) = (levels[0], levels[1])
        // The submenu is further left, beside its parent, and no higher than its item; the ground above it, beside the
        // parent, is in neither popup, and is the desk, as it is a little further left.
        check(b[1] < a[1] && b[1] + b[3] > a[1] && b[2] > a[2] + 2, "the submenu is beside its parent, lower than its top")
        let gap = composed(ns, b[1] + b[3] / 2, a[2] + 1), desk = composed(ns, max(0, b[1] - 8), a[2] + 1)
        check(gap != nil && gap == desk, "the pixel between the levels is the desk, not the menu's chrome")
      } else {
        check(false, "the two popups have places")
      }
      print("qemu: sendkey left")
      check(within(10) { popups(ns).count == 1 }, "Left closes the submenu's popup, not the menu's")
      print("qemu: sendkey right")
      check(within(10) { popups(ns).count == 2 }, "Right opens it again")
      print("qemu: sendkey esc")
      check(within(10) { popups(ns).isEmpty && numbers(ns, "menu open").isEmpty }, "Escape closes every level and its popup")
    }

    if panel.count == 4 {
      // Again and again, with nothing else on the desk drawing: a frame lost is then never made good by another's.
      check(Settings.set(Settings.gauges, .bool(false), ns) && within(15, { says(ns, "gauges off") }), "the gauges off")
      openAndClose(ns, 30, at: panel[0] + 40, "with the desk still")
      _ = Settings.set(Settings.gauges, .bool(true), ns)
      check(within(15) { says(ns, "gauges on") }, "the gauges on")
      openAndClose(ns, 30, at: panel[0] + 40, "with the gauges drawing")
      // And beside a window that takes every vblank, then with every core busy too.
      for (threads, when) in [(0, "beside a window that presents"), (4, "beside it with the cores busy")] {
        let busy = Busy(threads: threads)
        check(within(15) { busy.presented.withLock { $0 } > 10 }, "a window presents")
        openAndClose(ns, 30, at: panel[0] + 40, when)
        busy.stop()
      }
      // At 150%, where a popup's size in points isn't its size in pixels.
      func scale(_ word: String) -> Bool {
        guard var ctl = try? ns.open("/svc/windows/ctl") else { return false }
        return (try? ctl.writeText("scale " + word)) != nil
      }
      check(scale("150") && within(15) { numbers(ns, "panel").count == 4 && numbers(ns, "panel")[2] > panel[2] }, "Deskbar's panel is at 150%")
      let large = numbers(ns, "panel")
      if large.count == 4 { openAndClose(ns, 30, at: large[0] + 40, "at 150%") }
      // Its place and its width, which a resize sets with the height: that one is what the panel shows, which changes as programs come and go.
      func isAt(_ place: [Int]) -> Bool { let n = numbers(ns, "panel"); return n.count == 4 && n[0..<3] == place[0..<3] }
      let back = scale("100") && within(15) { isAt(panel) }
      if !back {
        func words(_ n: [Int]) -> String { n.map { "\($0)" }.joined(separator: " ") }
        Log.error("deskbar-test: the panel was at \(words(panel)), at 150% at \(words(large)); Deskbar says now:")
        for l in status(ns) { Log.error("deskbar-test:   " + l) }
        Log.error("deskbar-test: and Radharc:")
        for l in (ns.readText("/svc/windows/status") ?? "").split(separator: "\n") { Log.error("deskbar-test:   " + l) }
      }
      check(back, "and at 100% again")
    }

    // Nobody at the desktop: idle, and no gauge read.
    check(within(40) { says(ns, "desktop idle") && says(ns, "sampler parked") },
          "with no input the desktop goes idle and the gauges' thread waits for someone to come")

    // Someone comes: active, and the gauges read.
    print("qemu: sendkey shift")
    check(within(15) { says(ns, "desktop active") && says(ns, "sampler reading") }, "a key makes the desktop active and the gauges read")
    check(within(15) { line(ns, "gauge Processor").map { $0.count == 3 && $0[2].hasSuffix("%") } ?? false },
          "the CPU gauge reads a percentage")
    check(status(ns).contains { $0.hasPrefix("gauge GPU ") } && status(ns).contains { $0.hasPrefix("gauge Memory ") }, "the GPU and Memory gauges are shown")

    // An app started: listed running while its window is open.
    if var ctl = try? ns.open("/svc/launcher/ctl") { _ = try? ctl.writeText("start minimal") }
    check(within(30) { says(ns, "running minimal 1") }, "minimal, started, is listed running with its window")
    check(says(ns, "icon minimal own"), "its row has the icon its manifest names, read from bootfs's lib/icons")
    check((ns.readText("/svc/launcher/apps") ?? "").hasPrefix("minimal\tMinimal\trunning\t"), "the launcher says it runs")
    let id = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n")
      .first { $0.hasSuffix(" minimal") }.flatMap { $0.split(separator: " ").first.flatMap { UInt32($0) } }
    // A menu goes with a press elsewhere, which Deskbar never hears of: it loses the focus. A press in the menu keeps it.
    let at = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").first { $0.hasSuffix(" minimal") }
      .map { $0.split(separator: " ").prefix(5).compactMap { Int($0) } } ?? []
    if at.count == 5, panel.count == 4 {
      check(click(ns, panel[0] + 40, 12) && within(10, { popups(ns).count == 1 }), "the menu opens with a window beside it")
      if let p = popups(ns).first, p.count == 5 {
        check(click(ns, p[1] + p[3] / 2, p[2] + p[4] * 45 / 100), "a press on a Recent item, in the menu's popup")
        check(within(10) { popups(ns).count == 2 && numbers(ns, "menu open").count == 4 },
              "a press in the menu keeps it open, its submenu out")
      }
      check(click(ns, at[1] + at[3] / 2, at[2] + at[4] / 2), "a press in the other window")
      check(within(10) { popups(ns).isEmpty && numbers(ns, "menu open").isEmpty }, "a press elsewhere closes the menu")
    } else {
      check(false, "minimal's place")
    }
    if let id, let wch = try? ns.connect("/svc/windows/windows") {
      var windows = RadharcIPC.WindowsClient(channel: wch)
      _ = try? windows.close(id: id)
      check(within(20) { !status(ns).contains { $0.hasPrefix("running minimal") } }, "closed, it's gone from Deskbar")
    } else {
      check(false, "minimal's window in the list")
    }

    // The gauges off: none is read.
    check(Settings.set(Settings.gauges, .bool(false), ns), "Deskbar:Gauges set off")
    check(within(15) { says(ns, "gauges off") && says(ns, "sampler parked") && line(ns, "gauge Processor") == nil },
          "with the gauges off, Deskbar reads and shows none")
    _ = Settings.set(Settings.gauges, .bool(true), ns)
    if panel.count == 4 { ending(ns, panel: panel) }

    Process.exit(code: finish())
  }
}
