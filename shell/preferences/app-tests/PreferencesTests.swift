// SPDX-License-Identifier: BSD-3-Clause

// The preference apps (preferences(4)), hosted, over settings in memory:
// Keyboard's numbers in their steps, in use as they change; Save, Use and
// Cancel, and the Edit menu; a size of the interface on trial; Appearance's
// choices; Deskbar's switches; another's change read again; Grants'
// recorded grants revoked.
// VECTRAOS_PREFERENCES_SAMPLE=FILE draws Keyboard's.

import Foundation
import GlyphAtlas
import Kit
import OpenType
import PreferencesApp
import Settings
import Testing
import TextLayout
import UICore

final class Store: SettingsStore {
  var kept: [String: SettingLayers] = [:]
  var recorded: [Grants.Entry] = []
  /// The volume takes nothing.
  var full = false
  func layers(_ s: Setting) -> SettingLayers { kept[s.name] ?? SettingLayers() }
  func use(_ s: Setting, _ v: SettingValue?) -> Bool {
    if full { return false }
    let saved = layers(s).saved
    kept[s.name] = SettingLayers(saved: saved, used: v == s.accept(saved) ? nil : v)
    return true
  }
  func attempt(_ s: Setting, _ v: SettingValue) -> Bool {
    if full { return false }
    kept[s.name, default: SettingLayers()].trying = v
    return true
  }
  func save(_ s: Setting, _ v: SettingValue) -> Bool {
    if full { return false }
    kept[s.name] = SettingLayers(saved: v)
    return true
  }
  var installed: [String] = []
  func themes() -> [String] { installed }
  func grants() -> [Grants.Entry] { recorded }
  func revoke(_ g: Grants.Entry) { recorded.removeAll { $0 == g } }
}

let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().path

func shipped(_ name: String) throws -> Theme {
  try Theme.resolve(ThemeStack(theme: name, variant: nil)) { n in
    (try? Data(contentsOf: URL(filePath: "\(repository)/ui/theme/themes/\(n)"))).map { [UInt8]($0) }
  }
}

func fonts() throws -> Fonts {
  var f = Fonts()
  for (path, role, weight) in [("barlow-condensed/BarlowCondensed-Medium.ttf", FontRole.ui, 500),
                               ("ibm-plex-sans/IBMPlexSans-Regular.ttf", .body, 400),
                               ("ibm-plex-mono/IBMPlexMono-Regular.ttf", .mono, 400)] {
    let data = try #require(try? Data(contentsOf: URL(filePath: "\(repository)/data/fonts/\(path)")))
    f.add(try Font([UInt8](data)), role: role, weight: weight)
  }
  return f
}

@MainActor func runner(_ app: PreferenceApp, scale: Float = 1) throws -> Runner {
  Runner(app: app, painter: Painter(theme: try shipped("neon-tab"), fonts: try fonts(), scale: scale,
                                    cache: GlyphCache(coverageSize: 1024, fieldSize: 128)), width: 420, height: max(app.height, 200))
}

/// Presses the button labelled `label` (the n-th, from 0).
@MainActor func press(_ r: Runner, _ label: String, _ n: Int = 0, role: Role = .button) throws {
  let found = r.ui.access.filter { $0.role == role && $0.label == label }
  let b = try #require(n < found.count ? found[n] : nil)
  let at = (b.x + b.width / 2, b.y + b.height / 2)
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, down: true, pressed: true))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, released: true))
  r.frame(FrameInput())
}

let delay = "Keyboard:RepeatDelay", rate = "Keyboard:RepeatRate"

@MainActor @Test func keyboardsNumbersMoveInStepsAndAreInUseAtOnce() throws {
  let store = Store()
  let app = PreferenceApp(area: "Keyboard", store: store)
  #expect(app.title == "Keyboard" && app.settings.map { $0.name } == [delay, rate, "Keyboard:Layout"])
  #expect(app.values == [.int(500), .int(30), .string("us")])
  let r = try runner(app)
  r.frame(FrameInput())
  try press(r, "+")  // the delay: 50 ms a step
  try press(r, "−", 1)  // the rate: 1 a step
  #expect(app.values == [.int(550), .int(29), .string("us")])
  #expect(store.kept[delay] == SettingLayers(used: .int(550)))
  // Never past the range.
  for _ in 0..<40 { app.set(0, .int(app.values[0].int! + 50)) }
  #expect(app.values[0] == .int(2000))
}

/// The buttons, left to right, and what each leaves.
@MainActor @Test func saveUseAndCancel() throws {
  func opened(_ store: Store) throws -> (PreferenceApp, Runner, () -> Int) {
    let app = PreferenceApp(area: "Keyboard", store: store)
    var closed = 0
    app.onClose = { closed += 1 }
    let r = try runner(app)
    r.frame(FrameInput())
    return (app, r, { closed })
  }
  let store = Store()
  store.kept[rate] = SettingLayers(saved: .int(20), used: .int(25))
  var (app, r, closed) = try opened(store)
  let x = ["Save", "Use", "Cancel"].map { l in r.ui.access.first { $0.role == .button && $0.label == l }?.x ?? -1 }
  #expect(x[0] > 0 && x[0] < x[1] && x[1] < x[2])

  // Cancel: what was in use as it opened, not what is saved.
  try press(r, "+")
  try press(r, "+", 1)
  #expect(store.kept[rate] == SettingLayers(saved: .int(20), used: .int(26)))
  try press(r, "Cancel")
  #expect(closed() == 1 && store.kept[delay]?.used == nil && store.kept[rate] == SettingLayers(saved: .int(20), used: .int(25)))

  // Use: left as it is.
  (app, r, closed) = try opened(store)
  try press(r, "+")
  try press(r, "Use")
  #expect(closed() == 1 && store.kept[delay] == SettingLayers(used: .int(550)))

  // Save: what is in use is saved, an earlier Use's with it; nothing else is.
  (app, r, closed) = try opened(store)
  try press(r, "Save")
  #expect(closed() == 1 && store.kept[delay] == SettingLayers(saved: .int(550)) && store.kept[rate] == SettingLayers(saved: .int(25)))
  #expect(store.kept["Keyboard:Layout"] == nil && app.values[0] == .int(550))
}

@MainActor @Test func escapeCancelsButOnlyShutsAnOpenMenu() async throws {
  let store = Store()
  let app = PreferenceApp(area: "Keyboard", store: store)
  var closed = 0
  app.onClose = { closed += 1 }
  let r = try runner(app)
  r.frame(FrameInput())
  try press(r, "+")
  let edit = try #require(r.ui.access.first { $0.label == "Edit" })
  let at = (edit.x + edit.width / 2, edit.y + edit.height / 2)
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, down: true, pressed: true))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, released: true))
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.label.contains("Defaults") })
  func escape() async {
    r.frame(FrameInput(keys: [KeyPress(.escape)]))
    for _ in 0..<5 {
      await Task.yield()
      r.frame(FrameInput())
    }
  }
  await escape()
  #expect(closed == 0 && !r.ui.access.contains { $0.label.contains("Defaults") })
  await escape()
  #expect(closed == 1 && store.kept[delay]?.used == nil)
}

@MainActor @Test func theEditMenusCommands() {
  let store = Store()
  store.kept[delay] = SettingLayers(saved: .int(700), used: .int(800))
  let app = PreferenceApp(area: "Keyboard", store: store)
  app.set(1, .int(40))
  app.defaults()
  #expect(app.values == [.int(500), .int(30), .string("us")] && store.kept[delay] == SettingLayers(saved: .int(700), used: .int(500)))
  app.lastSaved()
  #expect(app.values[0] == .int(700) && store.kept[delay] == SettingLayers(saved: .int(700)))
  app.asOpened()
  #expect(app.values[0] == .int(800))
}

/// Another program's change while the window is open is not Cancel's to undo.
@MainActor @Test func cancelLeavesAnothersChange() {
  let store = Store()
  let app = PreferenceApp(area: "Keyboard", store: store)
  app.set(0, .int(550))
  app.set(1, .int(40))
  // Another uses a rate, and one saves a delay, which ends the one in use.
  store.kept[rate] = SettingLayers(used: .int(50))
  store.kept[delay] = SettingLayers(saved: .int(900))
  app.reload()
  #expect(app.values[0] == .int(900) && app.values[1] == .int(50))
  app.set(1, .int(51))
  app.cancel()
  #expect(store.kept[rate] == SettingLayers(used: .int(50)) && store.kept[delay] == SettingLayers(saved: .int(900)))
  // Saved by `attr`, under the one in use: that is what Cancel uncovers.
  let again = PreferenceApp(area: "Keyboard", store: store)
  again.set(0, .int(950))
  store.kept[delay]?.saved = .int(600)
  again.reload()
  #expect(again.values[0] == .int(950))
  again.cancel()
  #expect(store.kept[delay] == SettingLayers(saved: .int(600)))
}

/// A size of the interface is on trial until it is kept.
@MainActor @Test func aSizeAsksToBeKept() throws {
  let scale = Settings.scale.name
  let store = Store()
  let app = PreferenceApp(area: "Appearance", store: store)
  let i = try #require(app.settings.firstIndex { $0.name == scale })
  let r = Runner(app: app, painter: Painter(theme: try shipped("neon-tab"), fonts: try fonts(), scale: 1,
                                            cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
                 width: 420, height: app.height)
  r.frame(FrameInput())
  try press(r, "200%", role: .toggle)
  #expect(store.kept[scale] == SettingLayers(trying: .string("200")) && app.trying == i)
  r.frame(FrameInput())
  try press(r, "Keep")
  #expect(store.kept[scale] == SettingLayers(used: .string("200")) && app.trying == nil && app.alert == nil)
  // Put back: the one in use before it.
  app.set(i, .string("300"))
  app.confirm(false)
  #expect(store.kept[scale] == SettingLayers(used: .string("200")))
  // Radharc ends the trial: the question goes with it.
  app.set(i, .string("300"))
  #expect(app.alert != nil)
  store.kept[scale]?.trying = nil
  app.reload()
  #expect(app.alert == nil && app.values[i] == .string("200"))
  app.cancel()
  #expect(store.kept[scale]?.value == nil)
  // The default size, and a shipped theme, need no asking; the user's does.
  #expect(!Settings.needsConfirming(Settings.scale, .string("automatic")) && !Settings.needsConfirming(Settings.theme, .string("nocturne"))
          && Settings.needsConfirming(Settings.theme, .string("mine")) && !Settings.needsConfirming(Settings.highContrast, .bool(true)))
}

@MainActor @Test func whatCannotBeSavedIsSaid() {
  let store = Store()
  let app = PreferenceApp(area: "Keyboard", store: store)
  var closed = 0
  app.onClose = { closed += 1 }
  app.set(0, .int(550))
  store.full = true
  app.save()
  #expect(closed == 0 && app.alert?.spec.mark == .stop && store.kept[delay] == SettingLayers(used: .int(550)))
  app.alert?.answered(.out)
  #expect(app.alert == nil)
}

@MainActor @Test func appearancesChoicesAndDeskbarsSwitches() throws {
  let store = Store()
  let look = PreferenceApp(area: "Appearance", store: store)
  let r = try runner(look)
  r.frame(FrameInput())
  #expect(r.ui.access.filter { $0.role == .toggle }.map { $0.label }.prefix(6)
    == ["Platinum Indigo", "Graphite", "Nocturne", "Workstation", "Cassette", "Neon Tab"])
  try press(r, "Neon Tab", role: .toggle)
  #expect(store.kept["Appearance:Theme"]?.used == .string("neon-tab"))
  let bar = PreferenceApp(area: "Deskbar", store: store)
  let rb = try runner(bar)
  rb.frame(FrameInput())
  try press(rb, "Gauges", role: .toggle)
  #expect(store.kept["Deskbar:Gauges"]?.used == .bool(false) && bar.values == [.bool(true), .bool(false)])
}

/// Each window is tall enough for its controls, in every theme: the
/// buttons at its foot are inside it, below the last choice.
@MainActor @Test(arguments: Settings.theme.choices) func everyControlIsInTheWindow(_ theme: String) throws {
  for area in ["Appearance", "Keyboard", "Mouse", "Deskbar"] {
    let app = PreferenceApp(area: area, store: Store())
    let r = Runner(app: app, painter: Painter(theme: try shipped(theme), fonts: try fonts(), scale: 1,
                                              cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
                   width: 420, height: app.height)
    r.frame(FrameInput())
    r.frame(FrameInput())
    let foot = try #require(r.ui.access.first { $0.label == "Cancel" })
    #expect(foot.y + foot.height <= app.height, "\(theme) \(area): \(foot.y + foot.height) in \(app.height)")
    let last = r.ui.access.filter { $0.role == .toggle }.map { $0.y + $0.height }.max() ?? 0
    #expect(last <= foot.y, "\(theme) \(area): a choice at \(last), the buttons at \(foot.y)")
    guard area == "Appearance", let dir = ProcessInfo.processInfo.environment["VECTRAOS_APPEARANCE_SAMPLES"] else { continue }
    var canvas = Canvas(width: 420, height: Int(app.height), color: 0x0A0A12)
    r.ui.painter.render(into: &canvas)
    var ppm = Array("P6\n\(canvas.width) \(canvas.height)\n255\n".utf8)
    for p in canvas.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
    try Data(ppm).write(to: URL(filePath: "\(dir)/\(theme).ppm"))
  }
}

/// A theme the user installed is offered with the shipped ones, however
/// many there are, and the window stays a size a screen has.
@MainActor @Test(arguments: [1, 40]) func installedThemesAreOffered(_ n: Int) throws {
  let store = Store()
  store.installed = (0..<n).map { "mine-\($0)" } + ["neon-tab"]
  let app = PreferenceApp(area: "Appearance", store: store)
  #expect(app.settings[0].choices.count == 6 + n)
  // (The least screen is 720 points tall, less a window's tab and border and the menu bars' strip.)
  #expect(app.height < 720 - 24 - 34)
  let r = Runner(app: app, painter: Painter(theme: try shipped("platinum-indigo"), fonts: try fonts(), scale: 1,
                                            cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
                 width: 420, height: app.height)
  r.frame(FrameInput())
  r.frame(FrameInput())
  let foot = try #require(r.ui.access.first { $0.label == "Cancel" })
  #expect(foot.y + foot.height <= app.height)
  if n == 1 { try press(r, "Mine 0", role: .toggle) } else { app.set(0, .string("mine-39")) }
  #expect(store.kept["Appearance:Theme"]?.trying == .string(n == 1 ? "mine-0" : "mine-39"))
}

@MainActor @Test func grantsAreListedAndRevoked() throws {
  let store = Store()
  store.recorded = [Grants.Entry(app: "recorder", service: "capture", allowed: true),
                    Grants.Entry(app: "editor", service: "clipboard", allowed: false)]
  let app = PreferenceApp(area: "Grants", store: store)
  #expect(app.isGrants && app.settings.isEmpty && app.grants.count == 2)
  let r = try runner(app)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.label == "recorder · capture" })
  #expect(r.ui.access.contains { $0.label == "Refused" })
  // No Save, Use or Cancel: a recorded grant is an answer, not a setting.
  #expect(!r.ui.access.contains { $0.role == .button && ["Save", "Use", "Cancel"].contains($0.label) })
  try press(r, "Revoke")
  #expect(store.recorded.map { $0.app } == ["editor"] && app.grants.map { $0.app } == ["editor"])
  // Another's revoke, read again.
  store.recorded = []
  app.reload()
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.label == "No grants recorded." })
}

@MainActor @Test func keyboardsPane() throws {
  let app = PreferenceApp(area: "Keyboard", store: Store())
  let r = try runner(app, scale: 2)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.label == "Repeat after (ms)" })
  guard let path = ProcessInfo.processInfo.environment["VECTRAOS_PREFERENCES_SAMPLE"] else { return }
  var canvas = Canvas(width: 840, height: 400, color: 0x0A0A12)
  r.ui.painter.render(into: &canvas)
  var ppm = Array("P6\n\(canvas.width) \(canvas.height)\n255\n".utf8)
  for p in canvas.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
  try Data(ppm).write(to: URL(filePath: path))
}
