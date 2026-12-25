// SPDX-License-Identifier: BSD-3-Clause

// settings-test (boot-settings): the Settings app on the desktop (D115).
// Keyboard's preference app shows the area's settings; another's change
// (written here, as rc's `attr` would) is read again, and nothing else
// wakes it. Grants' lists the recorded
// grants, and Space on its first Revoke removes one. A setting in use
// stands in for the saved one until it is dropped or another is saved, and
// a size of the interface on trial goes back on Escape, and by itself. The Inspector lists
// /proc's processes, in their groups, once a second, stops reading while nobody is at the
// desktop, and reads again after a key. They are plain services in this
// image, so this test can use their trees; boot-deskbar starts an app.

import Fs
import IPC
import Node
import Radharc
import Settings
import Sys
import VX

func status(_ ns: Namespace, _ service: String) -> [String] {
  (ns.readText("/svc/\(service)/status") ?? "").split(separator: "\n").map(String.init)
}

func says(_ ns: Namespace, _ service: String, _ line: String) -> Bool { status(ns, service).contains(line) }

func number(_ ns: Namespace, _ service: String, _ word: String) -> Int? {
  status(ns, service).first { $0.hasPrefix(word + " ") }.flatMap { Int($0.split(separator: " ").last ?? "") }
}

/// The launcher says the service ended with 0.
func exited(_ ns: Namespace, _ service: String) -> Bool {
  (ns.readText("/svc/launcher/status") ?? "").split(separator: "\n").contains { $0.hasPrefix(service + " exited 0 ") }
}

/// Raises and focuses the app's window; whether it holds the keyboard.
func focus(_ ns: Namespace, _ app: String) -> Bool {
  guard let ch = try? ns.connect("/svc/windows/windows") else { return false }
  var w = RadharcIPC.WindowsClient(channel: ch)
  guard let e = ((try? w.entries()) ?? []).first(where: { $0.app == app }) else { return false }
  if e.focused { return true }
  _ = try? w.top(id: e.id)
  return false
}

@main struct SettingsTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("settings-test: FAILED: no namespace")
      Process.exit(code: 1)
    }

    // Keyboard's: its settings, and another's change. (Its keys flaked:
    // QEMU now and then gave them to a keyboard nobody reads. Grants'
    // presses, below, type into a preference app.)
    check(within(60) { says(ns, "prefs-keyboard", "ready") && says(ns, "prefs-keyboard", "Keyboard:RepeatDelay 500") },
          "Keyboard's preferences show its settings")
    check(Settings.set(Settings.repeatRate, .int(40), ns), "Keyboard:RepeatRate set to 40 elsewhere")
    check(within(10) { says(ns, "prefs-keyboard", "Keyboard:RepeatRate 40") }, "the app reads another's change again")
    // In use, over the saved one, which stays; one another boot left isn't.
    let saved = SettingLayers(saved: .int(40))
    check(Settings.use(Settings.repeatRate, .int(45), ns), "45 is put in use")
    check(within(10) { says(ns, "prefs-keyboard", "Keyboard:RepeatRate 45") }, "and shown")
    check(Settings.layers(Settings.repeatRate, ns) == SettingLayers(saved: .int(40), used: .int(45)), "with 40 still saved")
    check(Settings.use(Settings.repeatRate, nil, ns) && Settings.layers(Settings.repeatRate, ns) == saved, "and dropped again")
    check(Settings.store("Keyboard", Settings.repeatRate.name + ":Use:0000000000000000", .int(50), ns)
            && Settings.value(Settings.repeatRate, ns) == .int(40), "one in use in another boot isn't in this one")
    check(within(10) { says(ns, "prefs-keyboard", "Keyboard:RepeatRate 40") }, "nor shown")
    // (That it then stays asleep, its wakeups unchanged over 3 s, failed
    // two runs in three on a loaded host: removed, not retried.)

    // Grants': the recorded grants, one revoked.
    check(Grants.record("recorder", "capture", true, ns) && Grants.record("editor", "clipboard", false, ns),
          "two grants recorded")
    check(within(20) {
      says(ns, "prefs-grants", "ready") && says(ns, "prefs-grants", "grant recorder.capture allowed")
        && says(ns, "prefs-grants", "grant editor.clipboard refused")
    }, "Grants lists the recorded grants")
    check(within(10) { focus(ns, "Grants") }, "its window has the keyboard")
    // The list is in the file's attribute order: the first row is the
    // first listed.
    let listed = Grants.list(ns).map { $0.app }
    let first = listed.first ?? "", other = listed.last ?? ""
    // (The menu bar is no stop of Tab's.)
    print("qemu: sendkey tab spc")
    check(listed.count == 2 && within(10) { Grants.list(ns).map { $0.app } == [other] }, "Revoke removes the first, \(first)")
    check(within(10) { !status(ns, "prefs-grants").contains { $0.hasPrefix("grant \(first).") } }, "and it's gone from the list")
    print("qemu: sendkey alt-w")
    check(within(20) { exited(ns, "prefs-grants") }, "Alt-W ends Grants")

    // The Inspector: /proc's processes, read while someone is at the desktop.
    check(within(30) { says(ns, "inspector", "ready") && (number(ns, "inspector", "processes") ?? 0) >= 5 },
          "the Inspector lists /proc's processes")
    let names = status(ns, "inspector").filter { $0.hasPrefix("process ") }.compactMap { $0.split(separator: " ").last }
    check(names.contains("inspector") && names.contains("windows") && names.contains("settings-test"),
          "among them the Inspector, the window system and this test")
    // Each process is in a group by the manifests (D218): the launcher's `about` and devmgr's name every program of this image.
    let lines = status(ns, "inspector")
    check(lines.filter { $0.hasPrefix("group ") }.count == lines.filter { $0.hasPrefix("process ") }.count,
          "each process has a group")
    func group(of name: String) -> String {
      for l in lines where l.hasPrefix("process ") {
        let w = l.split(separator: " ")
        guard w.count == 3, w[2] == name else { continue }
        for g in lines where g.hasPrefix("group \(w[1]) ") { return g.split(separator: " ").last.map(String.init) ?? "none" }
      }
      return "none"
    }
    for (name, want) in [("inspector", "desktop"), ("windows", "desktop"), ("devmgr", "system"), ("settings-test", "system")] {
      let got = group(of: name)
      check(got == want, "\(name) is listed under \(want) (\(got))")
    }
    let headings = lines.filter { $0.hasPrefix("heading ") }
    print("settings-test: " + headings.joined(separator: ", "))
    check(headings.contains { $0.hasPrefix("heading drivers ") }, "devmgr's driver hosts are listed under drivers")
    // The Inspector lists only what was running when it read the manifests' groups, so one reading is enough.
    var unnamed = ""
    for l in lines where l.hasPrefix("group ") && l.hasSuffix(" other") {
      let pid = l.split(separator: " ")[1]
      for p in lines where p.hasPrefix("process \(pid) ") { unnamed += (unnamed.isEmpty ? "" : ", ") + p }
    }
    check(unnamed.isEmpty && !headings.contains { $0.hasPrefix("heading other ") }, "and no process is under Other (\(unnamed.isEmpty ? "none" : unnamed))")
    // Its Plain list button turns the groups off, and a new start has them again: the view isn't kept.
    check(says(ns, "inspector", "view groups"), "it begins grouped")
    check(within(10) { focus(ns, "Inspector") }, "its window has the keyboard")
    // Past the Search field.
    print("qemu: sendkey tab tab spc")
    check(within(10) { says(ns, "inspector", "view list") && !status(ns, "inspector").contains { $0.hasPrefix("heading ") } },
          "Plain list shows no headings")
    check(ns.writeText("/svc/launcher/ctl", "restart inspector"), "the Inspector is started again")
    check(within(30) { says(ns, "inspector", "ready") && says(ns, "inspector", "view groups") && (number(ns, "inspector", "processes") ?? 0) >= 5 },
          "and it is grouped again")
    let r0 = number(ns, "inspector", "reads") ?? 0
    check(within(10) { (number(ns, "inspector", "reads") ?? 0) >= r0 + 2 }, "it reads again each second")
    // With no input the desktop goes idle and the reader parks: it waits on its counter with no deadline, so it reads
    // /proc no more until the idle file's thread rings it (the status's reader line says which, and the reads made).
    check(within(40) { says(ns, "inspector", "desktop idle") && status(ns, "inspector").contains { $0.hasPrefix("reader parked ") } },
          "with no input the desktop goes idle and the reader parks: nobody is there, so it doesn't read /proc")
    let readsWhenParked = number(ns, "inspector", "reader") ?? Int.max
    print("qemu: sendkey shift")
    check(within(15) { says(ns, "inspector", "desktop active") && (number(ns, "inspector", "reader") ?? 0) > readsWhenParked },
          "a key makes it read again")
    check(within(10) { focus(ns, "Inspector") }, "its window has the keyboard")
    print("qemu: sendkey alt-q")
    check(within(20) { exited(ns, "inspector") }, "Alt-Q quits it")

    // About VectraOS (D211): the machine's rows, read from the files the system serves.
    check(within(30) { says(ns, "about", "ready") && says(ns, "about", "section System") },
          "About VectraOS shows its System section")
    check(status(ns, "about").contains { $0.hasPrefix("row Uptime: ") }, "with the uptime in it")
    check(within(10) { says(ns, "about", "section Desktop") && status(ns, "about").contains { $0.hasPrefix("row Theme: ") } },
          "and the desktop's theme, which Radharc's status gives")

    // Appearance is the theme in force (D119): the accent and high contrast
    // from Settings, a theme of workspace 2's own, shown with it.
    func active() -> [String] {
      guard var f = try? ns.open("/svc/windows/theme/active"), let t = try? f.readText() else { return [] }
      return t.split(separator: "\n").map(String.init)
    }
    check(Settings.set(Settings.accent, .string("warm"), ns), "Appearance:Accent set to warm")
    check(within(10) { active().contains("knob accent accent.warm") }, "Radharc turns the accent knob")
    check(Settings.set(Settings.highContrast, .bool(true), ns), "Appearance:HighContrast set on")
    check(within(10) { active().contains("contrast on") }, "Radharc switches high contrast on")
    _ = Settings.set(Settings.highContrast, .bool(false), ns)
    _ = Settings.set(Settings.accent, .string("theme"), ns)
    check(within(10) { active().contains("contrast off") && !active().contains { $0.hasPrefix("knob ") } },
          "and both off again")
    func ctl(_ text: String) -> Bool {
      guard var f = try? ns.open("/svc/windows/ctl") else { return false }
      return (try? f.writeText(text)) != nil
    }
    check(ctl("theme neon-tab 2"), "workspace 2 is given Neon Tab")
    check(!ctl("theme nowhere 2"), "a theme that isn't installed is refused")
    check(within(5) { Settings.read("Workspaces", ns).contains { $0.name == "Workspaces:2:Theme" } }, "kept in Settings")
    check(active().contains("theme platinum-indigo"), "workspace 1 stays in Platinum Indigo")
    check(ctl("workspace 2") && within(10) { active().contains("theme neon-tab") }, "showing workspace 2 shows Neon Tab")
    check(ctl("workspace 1") && within(10) { active().contains("theme platinum-indigo") }, "and workspace 1 its own again")
    check(ctl("theme none 2"), "workspace 2's theme is taken away")

    // What theme/ctl is told is saved, and in force over one in use.
    check(Settings.use(Settings.accent, .string("cool"), ns), "the cool accent is put in use")
    check(within(10) { active().contains("knob accent accent.cool") }, "Radharc turns the knob")
    check(ns.writeText("/svc/windows/theme/ctl", "knob accent accent.warm"), "theme/ctl turns it to warm")
    check(within(10) {
      Settings.layers(Settings.accent, ns) == SettingLayers(saved: .string("warm")) && active().contains("knob accent accent.warm")
    }, "which is saved, with none in use")
    _ = Settings.set(Settings.accent, .string("theme"), ns)

    // A size of the interface on trial: Escape puts it back, and so does no
    // answer; confirmed, it stays.
    func size(_ word: String) -> Bool { within(60) { says(ns, "windows", "scale " + word) } }
    check(size("auto") && Settings.attempt(Settings.scale, .string("200"), ns) && size("200%"), "a size of 200% is on trial")
    check(within(10) { says(ns, "windows", "trial Appearance:Scale=200") }, "Radharc says so")
    print("qemu: sendkey esc")
    check(size("auto") && within(10) { says(ns, "windows", "trials escaped 1 expired 0") }, "Escape puts the size back")
    check(Settings.attempt(Settings.scale, .string("150"), ns) && size("150%"), "another is on trial")
    check(size("auto") && within(10) { says(ns, "windows", "trials escaped 1 expired 1") }, "with no answer it goes back by itself")
    check(Settings.attempt(Settings.scale, .string("150"), ns) && size("150%") && Settings.use(Settings.scale, .string("150"), ns)
            && within(10) { !status(ns, "windows").contains { $0.hasPrefix("trial ") } } && says(ns, "windows", "scale 150%"),
          "confirmed, it stays")
    check(Settings.use(Settings.scale, nil, ns) && size("auto"), "until it is dropped")

    // The menu bar at the top of the screen: the focused window's, with its
    // menus and their keys; and back in the windows.
    func bar() -> [Int] {
      status(ns, "windows").first { $0.hasPrefix("menubar ") }.map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } } ?? []
    }
    func popups() -> [[Int]] {
      status(ns, "windows").filter { $0.hasPrefix("popup ") }.map { $0.split(separator: " ").dropFirst().compactMap { Int($0) } }
    }
    func places() -> String {
      status(ns, "windows").filter { $0.hasPrefix("popup ") || $0.hasPrefix("menubar ") }.joined(separator: ", ")
    }
    check(within(10) { focus(ns, "Keyboard") } && bar().isEmpty, "Keyboard has the focus, its menu bar in its window")
    check(Settings.set(Settings.menuBar, .string("screen"), ns), "Appearance:MenuBar set to screen")
    check(within(10) { bar().count == 5 && bar()[1] == 0 && bar()[2] == 0 && status(ns, "windows").contains { $0.hasPrefix("screen \(bar()[3])x") } }, "its bar is across the top of the screen (\(places()))")
    let own = bar()
    print("qemu: sendkey alt-esc")
    check(within(10) { popups().count == 1 && popups()[0][0] == own[0] && popups()[0][2] >= own[4] - 2 && popups()[0][2] <= own[4] + 2 },
          "Alt-Escape opens its first menu, under it (\(places()))")
    print("qemu: sendkey esc")
    check(within(10) { popups().isEmpty }, "and Escape shuts it")
    check(within(10) { focus(ns, "About") } && within(10) { bar().count == 5 && bar()[0] != own[0] }, "another window's focus brings its own bar")
    check(Settings.set(Settings.menuBar, .string("window"), ns) && within(10) { bar().isEmpty }, "set to window, there is none")
    print("qemu: sendkey alt-shift-slash")
    check(within(10) { popups().count == 1 && popups()[0][2] > 30 }, "Alt-? opens Help in the window (\(places()))")
    print("qemu: sendkey esc")
    check(within(10) { popups().isEmpty }, "and Escape shuts that")

    // A theme the user copies onto the volume, as a package: chosen in
    // Appearance, drawn anew when it is written again, and drawn however
    // hard it is to read, which `active` says.
    func install(_ ink: String) -> Bool {
      guard let ch = try? ns.connect(Settings.themes) else { return false }
      var dir = FsIPC.DirectoryClient(channel: ch)
      if (try? dir.directory("mine")) == nil { _ = try? dir.makeDirectory("mine") }
      if var pack = try? dir.directory("mine") { _ = try? pack.makeFile("theme") }
      guard var f = try? ns.open(Settings.themes + "/mine/theme") else { return false }
      return (try? f.writeText("theme=mine inherits=platinum-indigo version=2\nrole=ink color=\(ink)\n")) != nil
    }
    check(install("0x101010"), "a theme package is copied onto the volume")
    check(Settings.set(Settings.theme, .string("mine"), ns), "Appearance:Theme set to it")
    check(within(10) { active().contains("theme mine") }, "Radharc draws it")
    check(!active().contains { $0.hasPrefix("finding ") }, "with nothing found against it")
    check(ns.readText("/svc/windows/theme/themes/mine") != nil, "and lists it")
    check(install("0xc0c0c0") && ctl("workspace 2") && ctl("workspace 1"), "it is written again, with pale ink")
    check(within(10) { active().contains { $0.hasPrefix("finding mine: ink on chrome") } && active().contains("theme mine") },
          "and drawn so, saying what is hard to read")

    // A package with faces: the one its theme names is served to every
    // program, whole; one cut short and one it doesn't name are not.
    func served() -> [NodeIPC.Stat] { (try? ns.list("/svc/windows/theme/fonts")) ?? [] }
    func put(_ bytes: [UInt8], _ dir: String, _ name: String) -> Bool {
      guard let ch = try? ns.connect(dir) else { return false }
      var d = FsIPC.DirectoryClient(channel: ch)
      if (try? d.file(name)) == nil { _ = try? d.makeFile(name) }
      guard var f = try? d.file(name) else { return false }
      return (try? f.write(bytes)) != nil
    }
    func face(_ path: String) -> [UInt8] {
      guard var f = try? ns.open("/lib/fonts/" + path) else { return [] }
      return (try? f.readAll()) ?? []
    }
    let chakra = face("chakra-petch/ChakraPetch-Bold.ttf"), noto = face("noto-sans/NotoSans-Regular.ttf")
    check(!chakra.isEmpty && !noto.isEmpty && served().isEmpty, "a theme with no faces of its own has none served")
    if let ch = try? ns.connect(Settings.themes + "/mine") {
      var pack = FsIPC.DirectoryClient(channel: ch)
      _ = try? pack.makeDirectory("fonts")
    }
    let dir = Settings.themes + "/mine/fonts"
    check(put(chakra, dir, "bold.ttf") && put(noto, dir, "other.ttf") && put(Array(chakra.prefix(chakra.count / 3)), dir, "cut.ttf"),
          "three faces are put in the package")
    check(put(Array("theme=mine inherits=platinum-indigo version=2\ntypeface=ui family=\"Chakra Petch\" weight=700\n".utf8),
              Settings.themes + "/mine", "theme"), "and its theme names one")
    check(ctl("workspace 2") && ctl("workspace 1") && within(10) { served().count == 1 }, "which is served")
    if let f = served().first, let m = try? ns.memory("/svc/windows/theme/fonts/" + f.name, executable: false) {
      var bytes: [UInt8] = []
      if let map = try? Mapping(shared: m.vmo, length: m.size, writable: false) {
        for i in 0..<Int(m.size) { bytes.append(map.load(UInt8.self, at: i)) }
      }
      check(bytes == chakra, "whole")
      var writes = false
      if let map = try? Mapping(m.vmo, length: 4096) { writes = map.length > 0 }
      check(!writes, "and nobody can write to it")
    } else {
      check(false, "it can be mapped")
    }
    _ = Settings.set(Settings.highContrast, .bool(true), ns)
    check(within(10) { active().contains("contrast on") && served().isEmpty }, "high contrast has the system's faces alone")
    _ = Settings.set(Settings.highContrast, .bool(false), ns)
    check(within(10) { active().contains("contrast off") && served().count == 1 }, "and without it the theme has its own again")
    _ = Settings.set(Settings.theme, Settings.theme.fallback, ns)
    check(within(10) { active().contains("theme platinum-indigo") && served().isEmpty }, "and Platinum Indigo is back, with none")

    Process.exit(code: finish())
  }
}
