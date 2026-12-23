# D224. Return never presses a button, the action comes first and the way out last, and a setting is tried before it is kept (2026-12-23, decided by the owner; built; amends D113, D111, D115 and D199)

The interface research weighs Be, Haiku, the Mac, Windows, GNOME 2,
OpenStep and the Amiga, and where they disagree it follows the Amiga.
`docs/design/hig.md` took three rules from it that go against decisions
of ours, and put them to the owner, who took them. No study settles
them: they are a choice, made once so that every app has the same one.

## Decided

- **Return never presses a button** (H-10.7). Space presses the button
  with the keyboard, and Escape is Cancel. In a field of one line, Return
  ends the field and presses nothing. A key pressed out of habit, or on
  its way to another window, then answers no question.
- **The action is at the left and the way out at the right** (H-10.1). A
  button is a verb. A destructive one is set apart from both.
- **Settings have Save, Use and Cancel** (H-11.6 to H-11.8). A change shows
  at once. Use keeps it until the machine restarts, Save for good, and
  Cancel, or closing the window, puts back what was there when it opened.

## What changes

- **D199:** the trusted prompt has no ringed default that Return answers.
- **D111:** the prompt's answers go from the one that allows, at the left,
  to Deny, at the right. Escape stays Deny, only physical input answers,
  and the hold on the first half second stays. The key that answers a
  question where the user types a key is a button, reached by Tab.
- **D115:** Defaults and Revert, with each change written at once, become
  Save, Use and Cancel. Defaults stays, as a menu's command. Grants has
  none of them: a revoked grant is gone at once.

## The kit's alert

The rules hold for every app because the kit lays the answers out: an app
says which is the action, which destroys and which is the way out
(`AlertSpec`), and can't choose the order, or leave out the way out.

- **It is drawn in its window**, not in one of its own. It is modal to that
  window alone, so being covered, moved and hidden with it is right, and it
  can't be lost behind the window it blocks. Radharc needs nothing new.
  Only an alert too big for its window goes past the edges, in a popup
  while the window has the focus.
- **It opens with no answer focused.** Space presses the focused answer, so
  a focus given at the start would let the next space typed answer it.

A program with no window of its own to ask in (Deskbar, for Restart) needs
a window whose content is the question. That comes with G2.

## The trusted prompt

- Its answers are Allow once, Allow this session, Always allow, then Deny
  at the right. All four were wider than the panel, which now grows.
- No button has the focus as the question shows. Tab goes to the first,
  and the half second's hold covers Space as it does a click.
- Return in a field goes on to the next field, then to the first button.
- **The lock screen keeps Return.** It is no choice between answers: the
  password is the answer, and a key pressed out of habit gives a wrong
  one. Unlock is a button too.
- The file chooser's keys are its view's (Tracker's), so Tab doesn't
  reach Open or Save, and nothing but the pointer presses them.

## Where a setting in use is kept

Decided by the owner, 2026-12-23. It is an attribute beside the saved one,
on the same file (D113), whose name ends with this boot's id:
`Appearance:Theme:Use:<boot>`. `Settings.read` gives it in place of the
saved one, so no reader changes and there is still one watch. After a
restart the id is another and the attribute counts for nothing.

- **The id is the launcher's**: 8 random bytes, `BOOT` in each process's
  `/env`. Nothing identified a boot before, and it needs nothing of the
  kernel. It outlasts a crash of fs or Radharc, and not a power cut.
- **Save writes the saved value, then removes the one in use.** What
  theme/ctl and Radharc's `scale` are told is saved the same way.
- **`attr` writes the saved value alone**, hidden while another is in use.
  To have it do more, a general file command would have to know settings.
- **Cancel leaves another program's change**: only what the window itself
  put in use is its to undo.
- **A preview is a setting in use.** If the preference app dies the value
  stays until the restart, and was never saved.

A setting that could leave a screen nobody can read (G5) is on trial first,
as `:Try:<boot>`: a size of the interface, and a theme the user installed.
Radharc puts it back after 15 seconds, or on Escape, unless it is confirmed.
It is Radharc's to do because it outlives the app that asked.

Not taken: clearing the values at boot, since a reader could apply a stale
one first; a tree in memory, which is lost when its server dies and is the
settings service D113 turned down; and the plain attribute as the one in
use with the saved one aside, since `attr`'s change would then take effect
and be lost at the restart without a word.

## Pages

radharc(4), factotum(4), preferences(4), settings(2), launcher(8),
manifest(6), uicore(2) and kit(2) changed with the code.
