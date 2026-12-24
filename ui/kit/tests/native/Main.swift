// SPDX-License-Identifier: BSD-3-Clause

// kit-test (boot-kit): Kit on the device.
// - The faces in /lib/fonts, and those Platinum Indigo's typefaces name.
// - The sample drawn as the host draws it (ui/kit/tests/kit-sample.tsv,
//   at /lib/kit), in the theme in force.
// - A form in a window of Radharc's, placed at 100, 100: its background
//   on the screen; Tab to its field, "Hi" typed (Shift from kbdfs's
//   keymap), Enter submitting it, Control-S running an action; a
//   click on a button (qemu.sh's `qemu: sendkey`, `qemu: mouse_move`,
//   `qemu: mouse_button`).
// - An alert wider than that window: on the screen past the window's edge,
//   the form hearing no key, Return answering nothing, Space the focused
//   answer; then its popup gone and the form typed in again.
// - Neon Tab loaded through theme/ctl: the window redrawn in it, the
//   sample drawn as recorded in it and its own faces; then Platinum Indigo.

// - An idle Kit window: its loop wakes only for a wake.
// - A menu whose rows come a frame after it, opened again and again: they
//   are shown though Radharc refused a frame of its popup's.
// - A second window opened: the first, losing the focus, isn't drawn
//   again.

import Kit
import KitPlatform
import KitSample
import Node
import Sys
import VX

/// The screen's pixel at x, y (Radharc's `pixel`), as six hex digits.
func pixel(_ ns: Namespace, _ x: Int, _ y: Int) -> String {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil,
    let text = try? p.readText()
  else { return "" }
  return String(text.filter { $0 != "\n" })
}

func hex(_ c: UInt32) -> String {
  let s = String(c & 0xFF_FFFF, radix: 16)
  return String(repeating: "0", count: 6 - s.count) + s
}

/// Until the screen's pixel at x, y is `want`, or 2 s.
/// Radharc's last theme switch: its frames and the switches timed (D119:
/// `theme switch N frames switches M`).
func themeSwitch(_ ns: Namespace) -> (frames: Int, count: Int)? {
  guard var f = try? ns.open("/svc/windows/status"), let text = try? f.readText(),
    let line = text.split(separator: "\n").first(where: { $0.hasPrefix("theme switch ") })
  else { return nil }
  let w = line.split(separator: " ")
  guard w.count == 6, let frames = Int(w[2]), let n = Int(w[5]) else { return nil }
  return (frames, n)
}

func themeSwitch(_ ns: Namespace, after count: Int) -> Int? {
  guard let s = themeSwitch(ns), s.count > count else { return nil }
  return s.frames
}

/// Reports the switch as a budget, the bench's to judge (limit 2).
func reportSwitch(_ ns: Namespace, _ name: String, after count: Int) -> Bool {
  var frames: Int?
  for _ in 0..<200 {
    frames = themeSwitch(ns, after: count)
    if frames != nil { break }
    Sys.sleep(until: Clock.monotonic() + 50_000_000)
  }
  guard let frames else { return false }
  print("kit-test: budget name=\(name) value=\(frames) unit=frames limit=2")
  return true
}

func shows(_ ns: Namespace, _ x: Int, _ y: Int, _ want: String) -> Bool {
  for _ in 0..<500 {
    if pixel(ns, x, y) == want { return true }
    sleep(until: .now + .milliseconds(20))
  }
  note("kit-test: pixel \(x),\(y) is \(pixel(ns, x, y)), not \(want)")
  return false
}

final class Form: App {
  var name = ""
  var submitted: String?
  var sent: String?
  var counted = 0
  var asking = false
  var answers: [AlertAnswer] = []
  var alert: Alert? {
    guard asking else { return nil }
    return Alert(AlertSpec("Send the form?", detail: "It can't be called back.", action: "Send",
                           destructive: "Throw away")) { [self] a in
      answers.append(a)
      asking = false
    }
  }
  var title: String { "Form" }
  var actions: [ActionHandler] {
    [ActionHandler(Action("form.send", label: "Send", key: KeyPress(.character(0x73), control: true))) { [self] _ in
       sent = name
     }]
  }
  var body: Group {
    VStack {
      Text("Name")
      TextField("Name", text: Binding(get: { [self] in name }, set: { [self] in name = $0 }), width: .pixels(200)) { [self] in submitted = $0 }
      HStack {
        Button(action: "form.send")
        Button("Count") { [self] in counted += 1 }
      }
    }
  }
}

/// A menu whose rows come a frame after it opens, as Deskbar's do once it has read the apps: nothing else is drawn after them.
final class LateMenu: App {
  var open = false
  /// Frames built since it opened, and how many rows it has.
  var built = 0
  var rows: Int { built < 2 ? 1 : 6 }
  var title: String { "Late" }
  var actions: [ActionHandler] { [ActionHandler(Action("late.row", label: "Row")) { _ in }] }
  var body: Group { LateMenuView(app: self) }
}

struct LateMenuView: View {
  let app: LateMenu
  func build(_ c: inout BuildContext, id: String) {
    if app.open { app.built += 1 }
    var entries: [MenuItem] = []
    for n in 0..<app.rows { entries.append(MenuItem("late.row", label: "Row \(n)")) }
    _ = c.ui.menu("late", shown: app.open, at: (10, 10), entries: entries, hasDefault: false)
  }
}

/// Opens the menu `times` over: its last rows are in its popup's pixels each time, though Radharc refuses each present its owner's frames make.
func lateMenus(_ ns: Namespace, _ times: Int) {
  guard let session = try? Session() else { return check(false, "a session for the menu") }
  let app = LateMenu()
  guard let w = try? session.open(app, width: 200, height: 260, at: (100, 100)) else { return check(false, "a window for the menu") }
  var refused = 0, shown = 0, opened = 0, looking = false
  // Every present of the popup but its own frames' is refused, so its rows come only if it asks for one.
  session.popupRefused = { own in
    if !own { refused += 1 }
    return !own
  }
  // The first menu's popup can't be opened with its first frame, as where the machine has run out of something: the next frame opens it.
  var unopened = 0
  session.popupUnopened = {
    unopened += 1
    return unopened == 1
  }
  let waker = session.waker
  session.afterFrame = { _ in
    if !app.open {
      if opened == times { return true }
      app.open = true
      app.built = 0
      opened += 1
      session.redraw(w)
    } else if app.built < 2 {
      session.redraw(w)
    } else if !looking {
      looking = true
      // Looked for by a thread of its own, so that the window's loop draws only what it asks for itself.
      _ = try? Sys.Thread.spawn {
        let found = rowsShown(ns, 6)
        sleep(until: .now + .milliseconds(1))
        lateFound.withLock { $0 = found }
        waker()
      }
    } else if let found = lateFound.withLock({ f in defer { f = nil }; return f }) {
      if found { shown += 1 }
      looking = false
      app.open = false
      session.redraw(w)
    }
    return false
  }
  session.run()
  print("kit-test: \(times) menus, \(refused) presents of theirs refused")
  check(unopened == times + 1, "a popup that couldn't be opened is opened with the next frame (\(unopened) asked for)")
  check(refused >= times, "the popup's presents were refused (\(refused))")
  check(shown == times, "a menu's rows that come a frame after it are shown each time (\(shown) of \(times))")
}

let lateFound = Locked<Bool?>(nil)

/// Whether Radharc's one popup comes to show `rows` rows: ink in each of as many equal bands of it, within 5 s.
func rowsShown(_ ns: Namespace, _ rows: Int) -> Bool {
  let end = Clock.monotonic() + 5_000_000_000
  while Clock.monotonic() < end {
    sleep(until: .now + .milliseconds(20))
    var place: [Int] = []
    for l in (ns.readText("/svc/windows/status") ?? "").split(separator: "\n") where l.hasPrefix("popup ") {
      place = l.split(separator: " ").dropFirst().compactMap { Int($0) }
    }
    guard place.count == 5, place[4] > 20 * rows, var p = try? ns.open("/svc/windows/pixel"),
      (try? p.writeText("\(place[1] + 6) \(place[2] + 6) \(place[3] - 12) \(place[4] - 12) 60 60")) != nil, let text = try? p.readText()
    else { continue }
    let lines = text.split(separator: "\n").dropFirst().map { Array($0.utf8) }
    guard lines.count == 60 else { continue }
    var bands = 0
    for b in 0..<rows {
      var ink = false
      for l in lines[(b * 10)..<(b * 10 + 10)] {
        for i in stride(from: 0, to: l.count - 5, by: 6) {
          for k in 0..<6 where l[i + k] != lines[0][k] { ink = true }
        }
      }
      if ink { bands += 1 }
    }
    if bands == rows { return true }
  }
  return false
}

/// The steps after the window's frames, each waiting for what the last
/// asked for.
enum Step { case shown, focused, typed, submitted, copied, pasted, sent, clicked, asked, answered, resumed, neon, platinum, accent, settle, idle, unfocused, done }

/// What an error of the session's says (Embedded Swift prints no `any Error`).
func words(_ e: any Error) -> String {
  if let e = e as? LoopError { return e.description }
  if let e = e as? WindowError { return e.description }
  return "an error of another kind"
}

@main struct KitTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("kit-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let installed = Session.installedFonts()
    check(installed.count == 16, "the faces in /lib/fonts are read (\(installed.count))")
    let session: Session
    do { session = try Session() } catch {
      Log.error("kit-test: FAILED: a session: \(words(error))")
      Process.exit(code: 1)
    }

    check(session.theme.name == "platinum-indigo", "the session is in the theme in force, Platinum Indigo")
    check([FontRole.display, .body, .mono, .ui].allSatisfy { session.fonts.has($0) },
          "its typefaces name a face for each role")

    var recorded: [String: String] = [:]
    for line in (ns.readText("/lib/kit/kit-sample.tsv") ?? "").split(separator: "\n") where !line.hasPrefix("#") {
      let f = line.split(separator: "\t").map(String.init)
      if f.count == 3 { recorded[f[0] + " " + f[1]] = f[2] }
    }
    func sampleAsRecorded() -> Bool {
      let d = KitSample.digest(KitSample.render(width: 640, height: 400, theme: session.theme, fonts: session.fonts))
      let want = recorded[session.theme.name + " 640x400"] ?? "nothing"
      if d != want { note("kit-test: the sample in \(session.theme.name) is \(d), recorded \(want)") }
      return d == want
    }
    check(sampleAsRecorded(), "the sample is drawn as the host draws it")

    let form = Form()
    let window: KitWindow
    do { window = try session.open(form, width: 320, height: 160, at: (100, 100)) } catch {
      Log.error("kit-test: FAILED: a window: \(words(error))")
      Process.exit(code: 1)
    }
    check(!window.drawsOnGPU, "the window is drawn on the CPU")
    // A point of the window's background, on the screen.
    let (bx, by) = (100 + 316, 100 + 156)
    var step = Step.shown
    // The theme switches Radharc had timed before the one asked for, and
    // the selection's colour before the accent turned.
    var switches = 0
    var accentWas: UInt32 = 0
    // The window's last drawing before another took the focus.
    var drawnAt: Deadline?
    var other: KitWindow?
    var tries = 0
    // The loop's wakes, and how many there were before the settling.
    var wakes = 0
    var wakesBefore = 0
    session.onWake = { wakes += 1 }
    let waker = session.waker
    func later(_ ms: Int64) {
      _ = try? Sys.Thread.spawn {
        sleep(until: .now + .milliseconds(ms))
        waker()
      }
    }
    func click(_ label: String, in w: KitWindow) -> Bool {
      guard let b = w.runner.ui.access.first(where: { $0.label == label }) else { return false }
      let pointer = (ns.readText("/svc/windows/status") ?? "").split(separator: "\n")
        .first { $0.hasPrefix("pointer ") }.map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } } ?? []
      guard pointer.count == 2 else { return false }
      let x = 100 + Int(b.x + b.width / 2), y = 100 + Int(b.y + b.height / 2)
      print("qemu: mouse_move \(x - pointer[0]) \(y - pointer[1])")
      print("qemu: mouse_button 1")
      print("qemu: mouse_button 0")
      return true
    }
    session.afterFrame = { w in
      switch step {
      case .shown:
        check(shows(ns, bx, by, hex(session.theme.color("chrome"))), "the window is drawn on the screen in the theme")
        print("qemu: sendkey tab")
        step = .focused
      case .focused where w.runner.ui.editingText:
        check(true, "Tab reaches the field")
        print("qemu: sendkey shift-h i")
        step = .typed
      case .typed where form.name == "Hi":
        check(true, "the keys type Hi")
        print("qemu: sendkey ret")
        step = .submitted
      case .submitted where form.submitted != nil:
        check(form.submitted == "Hi", "Enter submits it")
        // Select all, copy, and paste at the end, through Radharc's clipboard: the paste once the copy is in, as a frame that hears
        // all the keys at once copies after the last of them.
        print("qemu: sendkey ctrl-a ctrl-c")
        step = .copied
        later(100)
      case .copied:
        guard Snarf.read() == "Hi" else {
          later(100)
          break
        }
        check(true, "Control-C copies the field's text, read by the focused window's program")
        print("qemu: sendkey end ctrl-v")
        step = .pasted
      case .pasted where form.name == "HiHi":
        check(true, "Control-V pastes it")
        print("qemu: sendkey ctrl-s")
        step = .sent
      case .sent where form.sent != nil && w.runner.running.isEmpty:
        check(form.sent == "HiHi", "Control-S runs the action")
        check(click("Count", in: w), "the pointer is sent to Count")
        step = .clicked
      case .clicked where form.counted > 0:
        check(form.counted == 1, "a click presses a button")
        form.asking = true
        later(50)
        step = .asked
      case .asked:
        // (Polled: the popup is drawn by this loop.)
        tries += 1
        guard pixel(ns, 100 - 34, 100 + 60) == hex(session.theme.color("chrome")) else {
          if tries > 200 {
            check(false, "an alert wider than its window is shown past its edge")
            return true
          }
          later(50)
          break
        }
        check(true, "an alert wider than its window is shown past its edge")
        // Return on the first answer, focused, gives none; Space gives the second.
        print("qemu: sendkey x tab ret tab spc")
        step = .answered
      case .answered where !form.answers.isEmpty:
        check(form.answers == [.destructive], "Return answers nothing, and Space gives the answer with the focus")
        check(form.name == "HiHi" && form.counted == 1, "the form heard none of the keys")
        print("qemu: sendkey tab")
        step = .resumed
      case .resumed where !w.runner.ui.alertShown && w.runner.ui.focus != 0:
        check(!(ns.readText("/svc/windows/status") ?? "").split(separator: "\n").contains { $0.hasPrefix("popup ") }, "the alert's popup is gone")
        guard var ctl = try? ns.open("/svc/windows/theme/ctl"), (try? ctl.writeText("load neon-tab\n")) != nil else {
          check(false, "Neon Tab is loaded")
          return true
        }
        step = .neon
      case .neon where session.theme.name == "neon-tab":
        check(true, "the session follows the theme to Neon Tab")
        check(shows(ns, bx, by, hex(session.theme.color("chrome"))), "the window is redrawn in it")
        check(session.fonts.has(.display) && sampleAsRecorded(), "the sample is drawn as recorded in it, in its faces")
        switches = themeSwitch(ns)?.count ?? 0
        guard var ctl = try? ns.open("/svc/windows/theme/ctl"), (try? ctl.writeText("load platinum-indigo\n")) != nil
        else {
          check(false, "Platinum Indigo is loaded again")
          return true
        }
        step = .platinum
      case .platinum where session.theme.name == "platinum-indigo":
        check(shows(ns, bx, by, hex(session.theme.color("chrome"))), "and back to Platinum Indigo")
        check(reportSwitch(ns, "theme.switch", after: switches), "Radharc times the switch between the two themes")
        // The accent knob (D119): the selection's colour changes.
        accentWas = session.theme.color("selection")
        switches = themeSwitch(ns)?.count ?? 0
        guard var ctl = try? ns.open("/svc/windows/theme/ctl"), (try? ctl.writeText("knob accent accent.cool\n")) != nil
        else {
          check(false, "the accent is turned")
          return true
        }
        step = .accent
      case .accent where session.theme.color("selection") != accentWas:
        check(true, "the session follows the accent knob")
        check(reportSwitch(ns, "theme.switch_knob", after: switches), "Radharc times the knob's switch")
        if var ctl = try? ns.open("/svc/windows/theme/ctl") { _ = try? ctl.writeText("knob accent default\n") }
        // What the changes left to do (catch-up presents, Settings kept)
        // done first.
        wakesBefore = wakes
        later(1000)
        step = .settle
      case .settle where wakes == wakesBefore + 1:
        later(1000)
        step = .idle
      case .idle where wakes == wakesBefore + 2:
        // The wake, and the frame it asks for.
        // Nothing is left to draw or time: its next wait has no deadline, so only a wake ends it.
        check(!session.hasDeadline, "an idle window's loop waits for an event, with no deadline")
        // Another window opened takes the focus: this one hears it, and
        // draws nothing again for it.
        drawnAt = window.renderedAt
        do { other = try session.open(Form(), width: 160, height: 80, at: (500, 100)) } catch {
          check(false, "a second window opens")
          return true
        }
        step = .unfocused
      case .unfocused where w === window && window.configuration?.focused == false:
        check(window.renderedAt == drawnAt, "a window that loses the focus isn't drawn again")
        step = .done
        return true
      default: break
      }
      return false
    }
    session.run()
    _ = window
    _ = other
    check(step == .done, "every step is taken")
    lateMenus(ns, 20)
    Process.exit(code: finish())
  }
}
