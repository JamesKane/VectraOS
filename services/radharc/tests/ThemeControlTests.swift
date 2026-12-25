// SPDX-License-Identifier: BSD-3-Clause

// The theme tree's ctl: load, variant and set change the theme in force
// and its generation; a theme that doesn't resolve is refused with its
// reason, and the one before stays; one under the floor is drawn, and
// what falls short is listed.

import Radharc
import Testing
import Themes

let shipped: [(name: String, text: [UInt8])] = ["platinum-indigo", "neon-tab"].map { ($0, installed($0)!) }

@Test func thePreferredThemeIsInForce() {
  let c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  #expect(c.name == "platinum-indigo" && c.variant == nil && c.generation == 1 && c.refusal == nil)
  #expect(c.theme.color("desk") & 0xFF_FFFF == 0x3F_5868)
  #expect(c.active == "theme platinum-indigo\nvariant none\ngeneration 1\ncontrast off\n")
  #expect(c.names == ["base", "platinum-indigo", "neon-tab"])
}

@Test func withoutItTheBase() {
  let c = ThemeControl(preferred: "platinum-indigo", installed: [])
  #expect(c.name == "base" && c.generation == 1)
  #expect(c.refusal == "platinum-indigo: no theme platinum-indigo")
}

@Test func commandsChangeTheThemeAndItsGeneration() throws {
  var c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  #expect(try c.command("load neon-tab\n"))
  #expect(c.name == "neon-tab" && c.generation == 2)
  #expect(c.theme.color("desk") & 0xFF_FFFF == 0x0A_0A12)
  #expect(try c.command("variant high-contrast"))
  #expect(c.variant == "high-contrast" && c.theme.color("desk") & 0xFF_FFFF == 0)
  #expect(try c.command("set selection 0x40c0ff"))
  #expect(c.theme.color("selection") & 0xFF_FFFF == 0x40_C0FF && c.generation == 4)
  #expect(c.active == "theme neon-tab\nvariant high-contrast\ngeneration 4\ncontrast off\nset selection 0x40c0ff\n")
  #expect(try c.command("variant none"))
  #expect(c.variant == nil && c.theme.color("selection") & 0xFF_FFFF == 0x40_C0FF)
  #expect(try c.command("load platinum-indigo"))
  #expect(c.sets.isEmpty && c.variant == nil && c.generation == 6)
}

@Test(arguments: [
  ("load nowhere", "nowhere: no theme nowhere"),
  ("variant dusk", "platinum-indigo: no variant dusk"),
  ("set ink nothing", "set:1: no role nothing"),
  ("reload", "reload: not load NAME, variant NAME|none, set ROLE COLOUR, contrast on|off or knob NAME VALUE|default"),
  ("knob depth 3", "no knob depth"),
  ("knob accent accent.nowhere", "user:1: no role accent.nowhere"),
] as [(String, String)])
func aRefusedCommandLeavesTheTheme(_ command: String, _ reason: String) {
  var c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  do {
    _ = try c.command(command)
    Issue.record("accepted: \(command)")
  } catch {
    #expect(error.reason == reason)
  }
  #expect(c.refusal == reason)
  #expect(c.name == "platinum-indigo" && c.generation == 1 && c.sets.isEmpty)
  #expect(c.theme.color("ink") & 0xFF_FFFF == 0x1D_1B17)
}

/// D133: whose machine it is may have the colours they like. What falls
/// short is said, and high contrast is always legible.
@Test func theFloorIsSaidNotEnforcedAndHighContrastIsTheWayBack() throws {
  var c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  #expect(c.findings.isEmpty)
  #expect(try c.command("set ink 0xc0c0c0"))
  #expect(c.theme.color("ink") & 0xFF_FFFF == 0xC0_C0C0 && c.refusal == nil)
  #expect(c.active.contains("finding platinum-indigo: ink on chrome is 1.2:1, under 4.5:1\n"))
  // A theme whose own high contrast can't be read: the base's is drawn.
  let dim = "theme=dim inherits=base\nrole=ink color=0x000000\n\nvariant=high-contrast\n\trole=ink color=0x101010\n"
  _ = c.install(shipped + [("dim", Array(dim.utf8))])
  #expect(try c.command("load dim"))
  #expect(try c.command("contrast on"))
  #expect(c.theme.color("ink") & 0xFF_FFFF == 0xFF_FFFF)
  #expect(ThemeCheck.floor(c.theme, setting: "").isEmpty && c.active.contains("the base theme's high contrast"))
  #expect(try c.command("contrast off"))
  #expect(c.theme.color("ink") & 0xFF_FFFF == 0)
}

/// Themes copied in, changed and taken away while it runs.
@Test func installedThemesChangeUnderIt() throws {
  func mine(_ desk: String) -> (name: String, text: [UInt8]) {
    ("mine", Array("theme=mine inherits=platinum-indigo version=2\nrole=desk color=\(desk)\n".utf8))
  }
  var c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  let same = c.install(shipped)
  #expect(!same)
  // One that isn't in force only joins the list.
  let joined = c.install(shipped + [mine("0x102030")])
  #expect(!joined && c.generation == 1 && c.names.contains("mine"))
  #expect(try c.command("load mine"))
  #expect(c.theme.color("desk") & 0xFF_FFFF == 0x10_2030 && c.generation == 2)
  // The one in force edited: drawn anew.
  let edited = c.install(shipped + [mine("0x405060")])
  #expect(edited && c.theme.color("desk") & 0xFF_FFFF == 0x40_5060 && c.generation == 3)
  // Broken, or taken away: what was drawn stays, and why is said.
  let broken = c.install(shipped + [mine("nothing")])
  #expect(!broken && c.theme.color("desk") & 0xFF_FFFF == 0x40_5060 && c.refusal == "mine:2: no role nothing")
  let gone = c.install(shipped)
  #expect(!gone && c.name == "mine" && c.refusal == "mine: no theme mine")
}

/// D119: the accent knob in the user's layer, high contrast over it, and
/// both kept across a load; Settings' values settled all at once.
@Test func knobsAndHighContrastAreTheUsersLayer() throws {
  var c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  #expect(c.theme.color("selection") & 0xFF_FFFF == 0x3E_6FB0)
  #expect(try c.command("knob accent accent.cool"))
  #expect(c.theme.color("selection") & 0xFF_FFFF == 0x1F_6B70 && c.theme.knob("accent") == "accent.cool")
  #expect(try c.command("load neon-tab"))
  #expect(c.knobs.map { $0.value } == ["accent.cool"] && c.theme.color("selection") & 0xFF_FFFF == 0x00_E5FF)
  #expect(try c.command("contrast on"))
  #expect(c.highContrast && c.theme.color("desk") & 0xFF_FFFF == 0)
  #expect(c.active.contains("contrast on\nknob accent accent.cool\n"))
  #expect(try c.command("knob accent default"))
  #expect(c.knobs.isEmpty)
  // Settings' values: nothing changes if they're as they are.
  #expect(try !c.settle(theme: "neon-tab", highContrast: true, knobs: []))
  let g = c.generation
  #expect(try c.settle(theme: "platinum-indigo", highContrast: false, knobs: [("accent", "accent.warm")]))
  #expect(c.generation == g + 1 && c.theme.color("selection") & 0xFF_FFFF == 0x7A_3E8C)
  // A knob a theme doesn't declare is left out, not refused.
  #expect(try c.settle(theme: "platinum-indigo", highContrast: false, knobs: [("accent", "accent.warm"), ("depth", "3")]))
  #expect(c.refusal == nil)
}

/// A command that leaves the stack as it is changes nothing and raises no generation, which every window that
/// follows the theme would redraw for; a CR ends a word as a line's end does.
@Test func aCommandThatChangesNothingRaisesNoGeneration() throws {
  var c = ThemeControl(preferred: "platinum-indigo", installed: shipped)
  let g = c.generation
  #expect(try !c.command("contrast off"))
  #expect(try !c.command("load platinum-indigo\r\n"))
  #expect(c.generation == g)
  #expect(try c.command("contrast on\r\n"))
  #expect(c.generation == g + 1)
}
