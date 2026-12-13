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
