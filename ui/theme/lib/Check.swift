// SPDX-License-Identifier: BSD-3-Clause

// theme check (theming.md §6 and §7, D108, D109): a theme resolves, every
// required role with it, and the floor holds, in every variant and at
// each knob's extremes (the others at their defaults):
// - ink, ink.dim and lcd.ink 4.5:1 against their surfaces, ink.on-select
//   on selection and ink.on-focus on focus, and each part's ink on its
//   own opaque fill (a part whose ink is its fill draws no text: a rule);
//   the desk's text is the `desktop` part's, judged as a part (a dark
//   desk beneath light windows writes its labels in a light ink);
// - control, the meanings and the lamps 3:1 against the surfaces they
//   sit on, the desk aside; the lamps distinct from each other;
// - what a surface says (D222), by luminance, so that it holds in greys: a
//   focused window differs from one behind in at least two ways, what can
//   be pressed or typed in has an edge at rest, a bevel's light and dark
//   are told apart, the focus ring is there, and disabled ink can be read.

public enum ThemeCheck {
  /// The findings for a theme and the layers over it, as `file:line:
  /// message` lines; none if it passes.
  public static func check(_ theme: String, layers: [ThemeLayer] = [], installed: (String) -> [UInt8]?)
    -> [String]
  {
    let chain: [ThemeFile]
    do { chain = try Theme.loadChain(theme, installed: installed) } catch { return [error.text] }
    var variants: [String?] = [nil]
    for f in chain { for v in f.variants where !variants.contains(where: { $0.map { same($0, v) } ?? false }) {
      variants.append(v)
    } }
    var findings: [String] = []
    for v in variants {
      let stack = ThemeStack(theme: theme, variant: v, layers: layers)
      let t: Theme
      do { t = try Theme.resolve(stack, installed: installed) } catch {
        findings.append(error.text)
        continue
      }
      findings += floor(t, setting: "")
      // Each knob at its extremes, the others at their defaults.
      for k in t.knobs {
        for value in extremes(k) where !same(value, k.value) {
          var s = stack
          s.knobs = [(k.name, value)]
          do { findings += floor(try Theme.resolve(s, installed: installed), setting: "knob \(k.name)=\(value)") } catch {
            findings.append(error.text)
          }
        }
      }
    }
    var unique: [String] = []
    for f in findings where !unique.contains(where: { same($0, f) }) { unique.append(f) }
    return unique
  }

  static func extremes(_ k: Knob) -> [String] {
    switch k.kind {
    case .role, .choice: k.options
    case .length, .scale: [number(k.min), number(k.max)]
    }
  }

  /// The floor's findings for one resolved theme.
  public static func floor(_ t: Theme, setting: String) -> [String] {
    var out: [String] = []
    var place = t.name
    if let v = t.variant { place += " (variant \(v))" }
    if !setting.isEmpty { place += " with " + setting }
    for r in Roles.required where !t.hasRole(r) { out.append(place + ": no role \(r)") }
    func need(_ a: String, on b: String, _ floor: Double) {
      guard t.hasRole(a), t.hasRole(b) else { return }
      let r = Contrast.ratio(t.color(a), t.color(b))
      if r < floor { out.append(place + ": \(a) on \(b) is \(ratioText(r)), under \(ratioText(floor))") }
    }
    for s in Roles.surfaces where !same(s, "desk") {
      need("ink", on: s, 4.5)
      need("ink.dim", on: s, 4.5)
    }
    for s in Roles.surfaces where !same(s, "desk") {
      need("link", on: s, 4.5)
      need("ink.disabled", on: s, disabledFloor)
    }
    need("ink.on-title", on: "title", 4.5)
    need("ink.on-title-behind", on: "title.behind", 4.5)
    need("ink.on-select", on: "selection", 4.5)
    need("ink.on-focus", on: "focus", 4.5)
    need("lcd.ink", on: "lcd", 4.5)
    for s in Roles.surfaces where !same(s, "desk") {
      need("control", on: s, 3)
      for m in Roles.meanings { need(m, on: s, 3) }
    }
    for l in Roles.lamps { need(l, on: "chrome", 3) }
    for (i, a) in Roles.lamps.enumerated() {
      for b in Roles.lamps[(i + 1)...] where t.hasRole(a) && t.hasRole(b) && t.color(a) & 0xFF_FFFF == t.color(b) & 0xFF_FFFF {
        out.append(place + ": \(a) and \(b) are the same colour")
      }
    }
    for c in t.classes {
      let s = t.style(c)
      guard s.fill >> 24 == 0xFF, s.ink >> 24 != 0, s.ink != s.fill else { continue }
      let r = Contrast.ratio(s.ink, s.fill)
      if r < 4.5 { out.append(place + ": part \(c)'s ink on its fill is \(ratioText(r)), under 4.5:1") }
      // The materials over the fill are ground to its text too: the worst
      // of a gradient's ends or a pattern's colours.
      let worst = grounds(s).map { Contrast.ratio(s.ink, $0) }.min() ?? r
      if worst < 4.5, r >= 4.5 {
        out.append(place + ": part \(c)'s ink on its gradient or pattern is \(ratioText(worst)), under 4.5:1")
      }
    }
    return out + structure(t, place)
  }

  /// Ink that can't act is dim, but read: WCAG sets no floor for it.
  static let disabledFloor = 2.0
  /// Two greys told apart at a glance, side by side.
  static let toldApart = 1.25

  /// The opaque colours of the materials over a style's fill.
  static func grounds(_ s: Style) -> [UInt32] {
    var out: [UInt32] = []
    for m in s.materials {
      switch m {
      case .gradient(let a, let b, _), .pattern(_, let a, let b, _):
        for c in [a, b] where c >> 24 == 0xFF { out.append(c) }
      default: break
      }
    }
    return out
  }

  /// The parts that are pressed or typed in, and what each sits on.
  static let actionable = [
    ("button", "chrome"), ("button.primary", "chrome"), ("toggle", "chrome"), ("popup", "chrome"),
    ("field", "chrome"), ("check", "chrome"), ("radio", "chrome"), ("slider.knob", "chrome"),
    ("scrollbar.thumb", ""),
  ]

  /// What no theme may take away (theming.md §6): meanings that a theme
  /// draws as it likes, but draws.
  static func structure(_ t: Theme, _ place: String) -> [String] {
    var out: [String] = []
    func differ(_ a: UInt32, _ b: UInt32) -> Bool {
      (a >> 24 == 0) != (b >> 24 == 0) || (a >> 24 != 0 && Contrast.ratio(a, b) >= toldApart)
    }
    // The focused window: hue alone is no cue, so colours count by
    // luminance; so do a glow and the boxes' depth.
    let tab = t.style("window.tab.focused"), behind = t.style("window.tab")
    let body = t.style("window.body.focused"), bodyBehind = t.style("window.body")
    let box = t.style("window.tab.widget.focused"), boxBehind = t.style("window.tab.widget")
    func bevelled(_ s: Style) -> Bool { s.materials.contains { if case .bevel = $0 { true } else { false } } }
    var cues = 0
    if differ(tab.fill, behind.fill) { cues += 1 }
    if differ(tab.ink, behind.ink) { cues += 1 }
    if differ(body.stroke, bodyBehind.stroke) || differ(body.fill, bodyBehind.fill) { cues += 1 }
    if differ(box.ink, boxBehind.ink) || differ(box.fill, boxBehind.fill) || bevelled(box) != bevelled(boxBehind) {
      cues += 1
    }
    if (body.glow > 0) != (bodyBehind.glow > 0) { cues += 1 }
    if cues < 2 {
      out.append(place + ": a focused window differs from one behind in \(cues) way\(cues == 1 ? "" : "s"), not two:"
        + " its title's ground, its title's ink, its border, its boxes or a glow, by luminance and not by hue alone")
    }
    // A box says what it does at rest, by its mark: on its own fill, or
    // the tab's where it has none.
    for (name, b, under) in [("window.tab.widget.focused", box, tab), ("window.tab.widget", boxBehind, behind)] {
      let grounds = [b.fill >> 24 == 0xFF ? b.fill : under.fill] + ThemeCheck.grounds(b)
      let r = grounds.map { Contrast.ratio(b.ink, $0) }.min()!
      if b.ink >> 24 != 0xFF || r < 3 { out.append(place + ": part \(name)'s mark on its box is \(ratioText(r)), under 3.0:1") }
    }
    // An edge at rest: a border, a fill, or a bevel's dark, at 3:1.
    for (name, surface) in actionable {
      let s = t.style(name)
      let ground = surface.isEmpty ? t.style("scrollbar").fill : t.color(surface)
      var best = 0.0
      if s.border > 0, s.stroke >> 24 == 0xFF { best = Contrast.ratio(s.stroke, ground) }
      if s.fill >> 24 == 0xFF { best = max(best, Contrast.ratio(s.fill, ground)) }
      for case .bevel(_, _, let dark, _) in s.materials {
        best = max(best, Contrast.ratio(dark != 0 ? dark : t.color("bevel.dark"), ground))
      }
      if best < 3 { out.append(place + ": part \(name) has no edge at rest: \(ratioText(best)) at most, under 3.0:1") }
    }
    // Raised and inset are one drawing with its light and dark swapped:
    // they are told apart only if those two are.
    for c in t.classes {
      for case .bevel(_, let own, let ownDark, _) in t.style(c).materials {
        let r = Contrast.ratio(own != 0 ? own : t.color("bevel.light"), ownDark != 0 ? ownDark : t.color("bevel.dark"))
        if r < 1.5 { out.append(place + ": part \(c)'s bevel is \(ratioText(r)) from light to dark, under 1.5:1") }
      }
    }
    let ring = t.style("focus")
    if ring.border <= 0 || ring.stroke >> 24 != 0xFF { out.append(place + ": part focus draws no ring") }
    for s in ["chrome", "well"] where ring.stroke >> 24 == 0xFF {
      let r = Contrast.ratio(ring.stroke, t.color(s))
      if r < 3 { out.append(place + ": part focus's ring on \(s) is \(ratioText(r)), under 3.0:1") }
    }
    return out
  }

  /// A bound as a theme file writes it: to four places, no trailing zeros.
  static func number(_ v: Double) -> String {
    let negative = v < 0
    var n = Int((negative ? -v : v) * 10000 + 0.5)
    var frac: [UInt8] = []
    for _ in 0..<4 {
      frac.insert(UInt8(ascii: "0") + UInt8(n % 10), at: 0)
      n /= 10
    }
    while frac.last == UInt8(ascii: "0") { frac.removeLast() }
    let tail = frac.isEmpty ? "" : "." + String(decoding: frac, as: UTF8.self)
    return (negative ? "-" : "") + String(n) + tail
  }
}
