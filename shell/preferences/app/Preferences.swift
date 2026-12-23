// SPDX-License-Identifier: BSD-3-Clause

// A preference app (preferences(4), D115; as Be had them: a small app an
// area, not one app with panes). It shows its area's settings
// (`Settings.all`'s), each with its control: − and + for a number (in
// steps that suit its range), a check box for a bool, radio buttons in a
// group for a string's choices. A change is in use at once (D224): Use
// leaves it so until the machine restarts, Save keeps it for good, and
// Cancel, Escape or closing the window puts back what was in use when it
// opened, but for a setting another program has changed since. One that
// could leave a screen nobody can read asks to be kept, and goes back
// otherwise (Radharc sees to that). Grants is an area of its own: the
// recorded grants (D111), each with Revoke, gone at once. Another's change
// (`attr`, another app) comes back through the host's watch (`reload`).

import Kit
import Settings
import UICore

/// Where settings are read and written (the volume's, natively; tests'
/// own).
@MainActor public protocol SettingsStore: AnyObject {
  func layers(_ s: Setting) -> SettingLayers
  /// In use until the machine restarts (nil: the saved one is), which ends
  /// a trial; on trial; saved for good. Whether it could.
  func use(_ s: Setting, _ v: SettingValue?) -> Bool
  func attempt(_ s: Setting, _ v: SettingValue) -> Bool
  func save(_ s: Setting, _ v: SettingValue) -> Bool
  /// The themes installed beside the shipped ones.
  func themes() -> [String]
  /// The recorded grants, and one revoked.
  func grants() -> [Grants.Entry]
  func revoke(_ g: Grants.Entry)
}

@MainActor public final class PreferenceApp: App {
  public let area: String
  public private(set) var settings: [Setting]
  let store: SettingsStore
  /// What Cancel puts back: each one's value in use when the app opened,
  /// or as another program has left it since (nil: the saved one).
  public private(set) var before: [SettingValue?] = []
  /// Each one's value in use, as this app last left or found it.
  var used: [SettingValue?] = []
  /// The values in force.
  public private(set) var values: [SettingValue] = []
  /// The one on trial.
  public private(set) var trying: Int?
  /// What couldn't be done, said in an alert.
  public private(set) var failure: String?
  /// Grants': the recorded grants.
  public private(set) var grants: [Grants.Entry] = []

  public init(area: String, store: SettingsStore) {
    self.area = area
    self.store = store
    let settings = PreferenceApp.settings(area, store)
    self.settings = settings
    for s in settings {
      let l = store.layers(s)
      used.append(l.used)
      values.append(s.accept(l.value))
    }
    before = used
    if isGrants { grants = store.grants() }
  }

  /// An area's settings, the themes the user installed among the choices.
  static func settings(_ area: String, _ store: SettingsStore) -> [Setting] {
    Settings.all.filter { $0.area == area }.map { s in
      guard s.name == Settings.theme.name else { return s }
      var s = s
      s.choices += store.themes().filter { !s.choices.contains($0) }
      return s
    }
  }

  public var title: String { area }
  public var isGrants: Bool { area == Grants.area }

  /// Read again (another changed them).
  public func reload() {
    settings = PreferenceApp.settings(area, store)
    for i in settings.indices { read(i, mine: false) }
    if isGrants { grants = store.grants() }
  }

  /// Reads one again. A value in use that isn't the one this app left is
  /// another's, which Cancel leaves.
  func read(_ i: Int, mine: Bool) {
    let l = store.layers(settings[i])
    if l.used != used[i], !mine { before[i] = l.used }
    used[i] = l.used
    values[i] = settings[i].accept(l.value)
    if l.trying != nil { trying = i } else if trying == i { trying = nil }
  }

  public func set(_ i: Int, _ v: SettingValue) {
    // A number steps up to its range's edge, not past it.
    var v = v
    if case .int(let n) = v, let r = settings[i].range { v = .int(min(max(n, r.0), r.1)) }
    let accepted = settings[i].accept(v)
    guard accepted != values[i] else { return }
    let s = settings[i]
    did(i, Settings.needsConfirming(s, accepted) ? store.attempt(s, accepted) : store.use(s, accepted))
  }

  /// One written: read back as it is now.
  func did(_ i: Int, _ could: Bool) {
    if !could { failure = "The setting couldn't be changed." }
    read(i, mine: true)
  }

  /// The one on trial kept, in use; or what was in use before it back.
  public func confirm(_ keep: Bool) {
    guard let i = trying else { return }
    did(i, store.use(settings[i], keep ? values[i] : used[i]))
  }

  public func defaults() { for i in settings.indices { set(i, settings[i].fallback) } }
  /// The saved ones, and the ones in use when the window opened.
  public func lastSaved() { for i in settings.indices where used[i] != nil { did(i, store.use(settings[i], nil)) } }
  public func asOpened() {
    for i in settings.indices where used[i] != before[i] || trying == i { did(i, store.use(settings[i], before[i])) }
  }
  var isChanged: Bool {
    for i in settings.indices where used[i] != before[i] { return true }
    return trying != nil
  }

  /// Save, Use and Cancel, each of which closes the window. A setting that
  /// couldn't be saved keeps it open, and stays in use.
  public func save() {
    var could = true
    for i in settings.indices {
      guard let v = used[i] else { continue }
      if !store.save(settings[i], settings[i].accept(v)) { could = false }
      read(i, mine: true)
    }
    if could { onClose?() } else { failure = "The settings couldn't be saved." }
  }
  public func use() { onClose?() }
  public func cancel() {
    asOpened()
    onClose?()
  }

  public var alert: Alert? {
    if let failure {
      return Alert(AlertSpec(failure, detail: "The volume didn't take the change.", mark: .stop, out: "Close")) { [self] _ in
        self.failure = nil
      }
    }
    guard let i = trying else { return nil }
    let s = settings[i]
    var what = "Keep this size of the interface?"
    if s.name == Settings.theme.name, case .string(let t) = values[i] {
      what = "Keep the theme \(PreferenceApp.shown(t, of: s))?"
    }
    return Alert(AlertSpec(what, detail: "Escape puts back the one before, and so does leaving this unanswered for 15 seconds.",
                           mark: .information, action: "Keep", out: "Put back")) { [self] answer in
      confirm(answer == .action)
    }
  }

  public func revoke(_ i: Int) {
    guard i < grants.count else { return }
    store.revoke(grants[i])
    grants = store.grants()
  }

  /// A long list of choices is in two columns.
  static func columns(_ s: Setting) -> Int { s.choices.count > 4 ? 2 : 1 }
  /// The most rows of choices shown at once; the rest scroll.
  static let mostLines = 6
  /// The rows its choices take.
  static func lines(_ s: Setting) -> Int { (s.choices.count + columns(s) - 1) / columns(s) }

  /// The window's height that shows every control, in logical pixels.
  public var height: Float {
    let cq = Theme.cqw
    if isGrants { return cq(8) + Float(max(grants.count, 4)) * cq(3.2) }
    var h = cq(8)
    for s in settings {
      h += s.choices.isEmpty ? cq(3.2) : cq(2.6) + Float(min(PreferenceApp.lines(s), PreferenceApp.mostLines)) * cq(1.7)
    }
    return h
  }

  /// A choice as the person reads it: a theme's id is its name, its words
  /// capitalized.
  static func shown(_ choice: String, of s: Setting) -> String {
    if s.name == Settings.theme.name {
      return choice.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
    switch choice {
    case "theme": return "The theme's own"
    case "cool": return "Cool"
    case "warm": return "Warm"
    case "automatic": return "Automatic"
    case "100", "125", "150", "175", "200", "250", "300": return choice + "%"
    case "us": return "US English"
    case "uk": return "UK English"
    case "de": return "German"
    default: return choice
    }
  }

  /// A number's step: 50 for ranges over a few hundred (milliseconds), else 1.
  static func step(_ s: Setting) -> Int64 {
    guard let r = s.range else { return 1 }
    return r.1 - r.0 > 300 ? 50 : 1
  }

  public var actions: [ActionHandler] {
    func ctrl(_ c: Character) -> KeyPress { KeyPress(.character(c.unicodeScalars.first!.value), control: true) }
    var all = [ActionHandler(Action("preferences.quit", label: "Close", key: ctrl("w"))) { [self] _ in cancel() }]
    if !isGrants {
      all.append(ActionHandler(Action("preferences.cancel", label: "Cancel", key: KeyPress(.escape))) { [self] _ in cancel() })
      all.append(ActionHandler(Action("preferences.defaults", label: "Defaults")) { [self] _ in defaults() })
      all.append(ActionHandler(Action("preferences.saved", label: "Last saved")) { [self] _ in lastSaved() })
      all.append(ActionHandler(Action("preferences.opened", label: "As opened")) { [self] _ in asOpened() })
    }
    return all
  }

  /// The app is done: its host closes its window.
  public var onClose: (() -> Void)?

  public var body: Group {
    VStack(width: .percent(1), height: .percent(1)) {
      if !isGrants {
        MenuBar([MenuSpec("Edit", entries: [
          MenuItem("preferences.defaults"),
          MenuItem("preferences.saved", dimmed: !used.contains { $0 != nil }),
          MenuItem("preferences.opened", dimmed: !isChanged),
          MenuItem("preferences.quit", ruleBefore: true),
        ])])
      }
      pane
    }
  }

  @ViewBuilder var pane: Group {
    VStack(class: "pane", width: .percent(1), height: .percent(1)) {
      if isGrants {
        if grants.isEmpty { Text("No grants recorded.") }
        let names = grants.map { $0.app + "." + $0.service }
        ForEach(Array(names.indices), id: { names[$0] }) { i in
          GrantRow(app: self, index: i)
        }
        Spacer()
      } else {
        let names = settings.map { $0.name }
        ForEach(Array(names.indices), id: { names[$0] }) { i in
          SettingRow(app: self, index: i)
        }
        Spacer()
        HStack(width: .percent(1)) {
          Spacer()
          Button("Save") { [self] in save() }.id("save")
          Spacer(Theme.cqw(0.6))
          Button("Use") { [self] in use() }.id("use")
          Spacer(Theme.cqw(0.6))
          Button("Cancel") { [self] in cancel() }.id("cancel")
        }
      }
    }
  }
}

/// A setting's label and its control.
struct SettingRow: View {
  let app: PreferenceApp
  let index: Int

  @MainActor func build(_ c: inout BuildContext, id: String) {
    let s = app.settings[index]
    let v = app.values[index]
    let i = index
    let a = app
    let cq = Theme.cqw
    switch v {
    case .int(let n):
      c.ui.open(id, class: "pane.row", width: .percent(1), height: .children(), axis: .horizontal)
      c.ui.label("label", s.label)
      c.ui.spacer("gap")
      let step = PreferenceApp.step(s)
      if c.ui.button("minus", "−") { a.set(i, .int(n - step)) }
      c.ui.box("value", class: "pane.value", text: "\(n)", width: .pixels(cq(4.5)), height: .percent(1),
               flags: [.text, .centred])
      c.ui.accessible(.label, label: s.label, value: "\(n)")
      if c.ui.button("plus", "+") { a.set(i, .int(n + step)) }
      c.ui.close()
    case .bool(let on):
      // A switch is a check box that carries its label (not a button that
      // says Off).
      c.ui.open(id, class: "pane.row", width: .percent(1), height: .children(), axis: .horizontal)
      if c.ui.checkbox("toggle", s.label, isOn: on) { a.set(i, .bool(!on)) }
      c.ui.close()
    case .string(let chosen):
      // One of several: radio buttons in a group under the setting's name.
      c.ui.openGroup(id, legend: s.label)
      let columns = PreferenceApp.columns(s)
      let scrolls = PreferenceApp.lines(s) > PreferenceApp.mostLines
      if scrolls {
        c.ui.openScroll("choices", width: .percent(1), height: .pixels(Float(PreferenceApp.mostLines) * cq(1.7)))
      }
      for row in 0..<PreferenceApp.lines(s) {
        c.ui.open("r\(row)", class: "default", width: .percent(1), height: .children(), axis: .horizontal)
        for k in row * columns..<min((row + 1) * columns, s.choices.count) {
          c.ui.open("k\(k)", class: "default", width: .percent(1 / Float(columns)), height: .children(), axis: .horizontal)
          let choice = s.choices[k]
          if c.ui.radio("c", PreferenceApp.shown(choice, of: s), isOn: choice == chosen) { a.set(i, .string(choice)) }
          c.ui.close()
        }
        c.ui.close()
      }
      if scrolls { c.ui.close() }
      c.ui.close()
      c.ui.box(id + ".space", width: .pixels(0), height: .pixels(cq(0.6)))
    }
  }
}

/// A recorded grant: the app and the service, its answer, and Revoke.
struct GrantRow: View {
  let app: PreferenceApp
  let index: Int

  @MainActor func build(_ c: inout BuildContext, id: String) {
    // (A Revoke earlier in this frame shortens the list; the next frame's
    // rows are the new list's.)
    guard index < app.grants.count else { return }
    let g = app.grants[index]
    let i = index
    let a = app
    let cq = Theme.cqw
    c.ui.open(id, class: "pane.row", width: .percent(1), height: .children(), axis: .horizontal)
    c.ui.label("label", g.app + " · " + g.service)
    c.ui.spacer("gap")
    c.ui.label("answer", g.allowed ? "Allowed" : "Refused")
    c.ui.box("g", width: .pixels(cq(0.5)), height: .pixels(0))
    if c.ui.button("revoke", "Revoke") { a.revoke(i) }
    c.ui.close()
  }
}
