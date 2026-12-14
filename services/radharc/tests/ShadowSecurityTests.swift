// SPDX-License-Identifier: BSD-3-Clause

// The composed desk is not read out while a trusted surface is up, nor between its going and the next compose, which
// is when its pixels leave the shadow (capture's frame on the boot framebuffer, and `pixel`).

import Radharc
import Testing

@Test func theShadowIsHeldBackUntilADeskWithoutTheQuestionIsComposed() throws {
  let s = Scene(width: 800, height: 600)
  var shadow = ShadowSecurity()
  shadow.composed(trusted: s.trusted)
  #expect(shadow.mayRead(trusted: s.trusted))
  let q = try question("ask=confirm thing=a", id: s.newPromptID())
  s.ask(q, now: 0)
  #expect(s.trusted && !shadow.mayRead(trusted: s.trusted))  // asked, not yet composed
  shadow.composed(trusted: s.trusted)  // the latch composes it in
  #expect(!shadow.mayRead(trusted: s.trusted))
  s.withdraw(q.id, now: 1)
  #expect(!s.trusted)
  #expect(!shadow.mayRead(trusted: s.trusted))  // dismissed, but the shadow still has its pixels
  #expect(!s.takeDamage().isEmpty)  // the next latch composes the desk again
  shadow.composed(trusted: s.trusted)
  #expect(shadow.mayRead(trusted: s.trusted))
}

@Test func theLockScreenHoldsTheShadowBackToo() {
  let s = Scene(width: 800, height: 600)
  var shadow = ShadowSecurity()
  s.setLocked(true, now: 0)
  shadow.composed(trusted: s.trusted)
  #expect(!shadow.mayRead(trusted: s.trusted))
  s.setLocked(false, now: 1)
  #expect(!shadow.mayRead(trusted: s.trusted))
  shadow.composed(trusted: s.trusted)
  #expect(shadow.mayRead(trusted: s.trusted))
}

/// `pixel` hides what the prompt or the lock drew, not the whole desk: the desk beneath a prompt reads (dimmed) once
/// composed; the panel reads black, now and until a compose without it; the lock screen hides all.
@Test func pixelHidesThePanelAndTheLockNotTheDeskBeneath() throws {
  let s = Scene(width: 800, height: 600)
  var shadow = ShadowSecurity()
  let q = try question("ask=confirm thing=a", id: s.newPromptID())
  s.ask(q, now: 0)
  let panel = try #require(s.promptLayout?.panel)
  shadow.composed(trusted: s.trusted, locked: s.locked, panel: s.promptLayout?.panel)
  #expect(shadow.hidesPixel(panel.x + 1, panel.y + 1, locked: s.locked, panel: s.promptLayout?.panel))
  #expect(!shadow.hidesPixel(20, 20, locked: s.locked, panel: s.promptLayout?.panel))  // the dimmed desk reads
  s.withdraw(q.id, now: 1)  // up no more, not yet composed: its panel is still in the shadow
  #expect(shadow.hidesPixel(panel.x + 1, panel.y + 1, locked: s.locked, panel: s.promptLayout?.panel))
  shadow.composed(trusted: s.trusted, locked: s.locked, panel: s.promptLayout?.panel)
  #expect(!shadow.hidesPixel(panel.x + 1, panel.y + 1, locked: s.locked, panel: s.promptLayout?.panel))
  s.setLocked(true, now: 2)
  #expect(shadow.hidesPixel(20, 20, locked: s.locked, panel: nil))
  shadow.composed(trusted: s.trusted, locked: s.locked, panel: nil)
  s.setLocked(false, now: 3)
  #expect(shadow.hidesPixel(20, 20, locked: s.locked, panel: nil))  // unlocked, the lock's pixels still there
  shadow.composed(trusted: s.trusted, locked: s.locked, panel: nil)
  #expect(!shadow.hidesPixel(20, 20, locked: s.locked, panel: nil))
}
