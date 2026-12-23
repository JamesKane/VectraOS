// SPDX-License-Identifier: BSD-3-Clause

// The trusted prompt's layout and wording (D199): lengths a whole number of times the screen's scale, a question
// in everyday words, the answers that allow at the left and Deny at the right, and which keys press them (D224).

import Radharc
import Testing

func ask(_ text: String, id: UInt64 = 1, asker: String = "factotum") throws -> PromptQuestion {
  try PromptQuestion(parsing: Array(text.utf8), id: id, asker: asker)
}

/// The prompt's lengths are cells' worth times the UI scale of the output it is on, a whole number of times (the
/// face is a bitmap), not the screen's width (D203, SC4): 2559 and 2560 pixels wide at 100% are the same.
@Test func thePromptScalesWithTheOutputsUIScale() throws {
  #expect(PromptLayout.scale(ui: 120) == 1 && PromptLayout.scale(ui: 180) == 1 && PromptLayout.scale(ui: 210) == 2)
  #expect(PromptLayout.scale(ui: 240) == 2 && PromptLayout.scale(ui: 300) == 2 && PromptLayout.scale(ui: 360) == 3)
  #expect(PromptLayout(try ask("ask=confirm app=a service=b\n"), screenWidth: 2559, screenHeight: 1440).scale == 1)
  #expect(PromptLayout(try ask("ask=confirm app=a service=b\n"), screenWidth: 2560, screenHeight: 1440).scale == 1)
  let q = try ask("ask=confirm app=mail service=mail\n")
  let one = PromptLayout(q, area: Rect(x: 0, y: 0, width: 1920, height: 1080), ui: 150)
  let two = PromptLayout(q, area: Rect(x: 0, y: 0, width: 3840, height: 2160), ui: 240)
  #expect(one.scale == 1 && two.scale == 2)
  #expect(two.panel.width == 2 * one.panel.width && two.buttons[0].height == 2 * one.buttons[0].height)
  #expect(two.buttons[0].width == 2 * one.buttons[0].width)
}

/// The question is in everyday words: the app, and where it is not the asker, the asker; the service's name (DL2).
@Test func theQuestionNamesNoServiceOrProcess() throws {
  let q = try ask("ask=confirm app=Chords service=shortcuts\n", asker: "radharc")
  let l = PromptLayout(q, screenWidth: 1280, screenHeight: 800)
  #expect(l.lines == ["Chords", "from radharc", "wants to use shortcuts"])
  let own = try ask("ask=confirm app=mail user=jk\n", asker: "mail")
  #expect(PromptLayout(own, screenWidth: 1280, screenHeight: 800).lines == ["mail", "wants to use user: jk"])
}

/// The ones that allow are at the left, Deny at the right and apart, all inside the panel however many there are.
@Test func theAnswersGoFromAllowToDeny() throws {
  for ui in [120, 240, 360] {
    let q = try ask("ask=confirm answers=always,session,once thing=x")
    let l = PromptLayout(q, area: Rect(x: 0, y: 0, width: 3840, height: 2160), ui: ui)
    #expect(q.answers.map { q.label($0) } == ["Allow once", "Allow this session", "Always allow", "Deny"])
    #expect(zip(l.buttons, l.buttons.dropFirst()).allSatisfy { $0.maxX < $1.x })
    #expect(l.buttons.allSatisfy { l.panel.intersection($0) == $0 })
    #expect(l.buttons[3].x - l.buttons[2].maxX >= PromptLayout.denyGap * l.scale)
    #expect(l.buttons[3].maxX == l.panel.maxX - PromptLayout.margin * l.scale)
  }
}

/// A key typed for what was there before answers nothing: no button has the focus as the question shows, and Return
/// never presses one. Tab goes to each in turn, and Space presses it, once the question is armed.
@Test func onlySpaceOnAButtonTabbedToAnswers() throws {
  let s = Scene(width: 800, height: 600)
  let t = Prompts.arming
  for (tabs, reply) in [(1, "once\n"), (2, "always\n"), (3, "deny\n"), (4, "once\n")] {
    let q = try ask("ask=confirm answers=always,once thing=x", id: s.newPromptID())
    s.ask(q, now: 0)
    _ = s.goToPrompt(now: 0)
    #expect(s.prompts.field == -1)
    for r: UInt32 in [0x0A, 0x0D, 0x20, 0x61] { #expect(s.promptTyped(r, now: t) == .none) }
    for _ in 0..<tabs { #expect(s.promptTyped(0x09, now: 0) == .redraw) }
    #expect(s.promptTyped(0x0D, now: t) == .none)
    #expect(s.promptTyped(0x20, now: t - 1) == .none)
    #expect(s.promptTyped(0x20, now: t) == .answered(id: q.id, reply: Array(reply.utf8)))
  }
  // The next question starts with none again, though the last left one.
  let next = try ask("ask=confirm thing=y", id: s.newPromptID())
  s.ask(next, now: 0)
  _ = s.goToPrompt(now: 0)
  #expect(s.promptTyped(0x20, now: t) == .none && s.prompts.showing?.id == next.id)
}
