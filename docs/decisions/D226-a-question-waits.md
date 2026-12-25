# D226. A question waits until the user goes to it: Super-Space is Radharc's (2026-12-23, decided by the owner; built; amends D111, D116)

The trusted prompt opened over whatever the user was typing in and had the
keyboard at once. Its half second's hold covered clicks and the keys that
answer, and not text: what was typed for another window went into a key's
fields, and Tab then Space, typed for that window, allowed a question. The
interface rules (`docs/design/hig.md`, G4) give a question the user did not
cause no key until the user goes to it.

## Decided

- **It waits as a notice** at the top of the screen: who asks, for what, and
  how to answer. It has no field and no button, so nothing in it invites a
  password, and the screen isn't dimmed. Dimmed now means that the prompt
  has the keys.
- **Meanwhile the keys are the window's.** Sent nowhere, any service could
  take the keyboard away by asking.
- **Super-Space goes to it, and leaves it again.** The chord is Radharc's
  always, as Control-Alt-Delete is, whether a question waits or not: a
  program that draws a prompt of its own never hears it, and so can't
  answer it. No chord of the default map is it.
- **A click on the notice goes to it too**, and answers nothing. The half
  second starts when the prompt has the keys.
- **Every question waits but two.** The lock's has nothing else to give the
  keys to. A chooser has them at once when the window asking is the focused
  one and has had input since it was, D112's rule for reading the clipboard:
  the user asked for it there, and typing presses neither of its buttons.
- **Not a gated service's**, though its app may be the focused one: an app
  can ask while the user types into it.
- **Not factotum's**, which has no window. Its `app=` is a name, which
  Radharc can't check against a window. It may be given the keys once
  factotum can hand over something that Radharc can.
- **It waits for good.** Nothing times out, and each question is gone to
  on its own.

## The cost

A key that a command in a terminal needs takes a chord more. Someone who
types the password without it types it into the terminal, which may show
it: that the notice has no field is all that guards against it.

## Pages

radharc(4), chords(4), factotum(4) and tracker(4) changed with the code.
