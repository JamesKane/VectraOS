// SPDX-License-Identifier: BSD-3-Clause

// The required roles (theming.md §2.1, D108's term.0 to term.15): every
// theme resolves each of them, its own or inherited, and the base theme
// gives them all. A role is added only with a page, a default in the base
// (from roles older themes have, so they keep working) and a new version:
// - 1: the first set.
// - 2: `face`, `link`, and a window's title and border, focused and behind
//   (D222), which each theme had named for itself.

public enum Roles {
  public static let version = 2

  public static let surfaces = ["desk", "chrome", "chrome.behind", "well", "menu", "panel", "face"]
  public static let edges = ["outline", "bevel.light", "bevel.dark", "control"]
  public static let ink = ["ink", "ink.dim", "ink.disabled", "ink.on-select", "ink.on-focus", "link"]
  public static let windows = ["title", "ink.on-title", "title.behind", "ink.on-title-behind", "border.focused",
                               "border.behind"]
  public static let meanings = ["focus", "selection", "live", "alert", "warning", "realtime"]
  public static let readouts = ["lcd", "lcd.ink"]
  public static let lamps = ["lamp.local", "lamp.agent", "lamp.egress", "lamp.swarm"]
  public static let terminal = (0..<16).map { "term." + String($0) }

  public static var required: [String] { surfaces + edges + ink + windows + meanings + readouts + lamps + terminal }
}
