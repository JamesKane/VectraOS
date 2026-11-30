// SPDX-License-Identifier: BSD-3-Clause

// The trusted prompt's layout and wording (D199): lengths a whole number of times the screen's scale, a question
// in everyday words, and a default button that Return answers.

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
  #expect(l.lines[0] == "Chords (from radharc)" && l.lines[1] == "wants to use shortcuts")
  let own = try ask("ask=confirm app=mail user=jk\n", asker: "mail")
  #expect(PromptLayout(own, screenWidth: 1280, screenHeight: 800).lines == ["mail", "wants to use user: jk"])
}

/// The default button is the least destructive answer, Return gives it, and labels are verbs (DL3).
@Test func theDefaultButtonIsTheLeastDestructiveAndReturnAnswersIt() throws {
  let s = Scene(width: 800, height: 600)
  let q = try ask("ask=confirm answers=always,session,once thing=x", id: s.newPromptID())
  let l = PromptLayout(q, screenWidth: 800, screenHeight: 600)
  #expect(q.defaultAnswer == .deny && l.defaultButton == 0)
  #expect(q.answers.map { q.label($0) } == ["Deny", "Always allow", "Allow this session", "Allow once"])
  s.ask(q, now: 0)
  #expect(s.promptTyped(0x0D, now: Prompts.arming - 1) == .none)
  #expect(s.promptTyped(0x0D, now: Prompts.arming) == .answered(id: q.id, reply: Array("deny\n".utf8)))
  let key = try ask("ask=key user?", id: s.newPromptID())
  #expect(key.defaultAnswer == .once && PromptLayout(key, screenWidth: 800, screenHeight: 600).defaultButton == 1)
}
