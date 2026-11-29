// SPDX-License-Identifier: BSD-3-Clause

// The trusted prompt's layout and wording (D199): lengths a whole number of times the screen's scale, a question
// in everyday words, and a default button that Return answers.

import Radharc
import Testing

func ask(_ text: String, id: UInt64 = 1, asker: String = "factotum") throws -> PromptQuestion {
  try PromptQuestion(parsing: Array(text.utf8), id: id, asker: asker)
}

/// The prompt's lengths are cells' worth times the screen's scale, so that it is no postage stamp at 4K (DL1).
@Test func thePromptScalesWithTheScreen() throws {
  #expect(PromptLayout.scale(screenWidth: 1280) == 1 && PromptLayout.scale(screenWidth: 1920) == 1)
  #expect(PromptLayout.scale(screenWidth: 3840) == 2 && PromptLayout.scale(screenWidth: 7680) == 3)
  let q = try ask("ask=confirm app=mail service=mail\n")
  let one = PromptLayout(q, screenWidth: 1920, screenHeight: 1080)
  let two = PromptLayout(q, screenWidth: 3840, screenHeight: 2160)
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
