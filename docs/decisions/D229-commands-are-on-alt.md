# D229. An app's commands are on Alt, and the kit sets their keys (2026-12-24, decided by the owner; built; amends D116, D217)

App shortcuts were on Control, which a terminal has to pass on to the
program in it. So Copy was Control-C in Tracker and had no key at all in
Terminal, and each app chose its own letters. The menus are next in the
interface guide (`docs/design/hig.md`), and they print these keys, so the
keys move first (G11, and G14 with it).

## Decided

- **Alt is for an app's commands, Control for control characters, Super for
  the system** (D116).
- **The kit has the standard commands**, label and key, in one table
  (`StandardCommand`). An app names the one it has. The letters don't change
  with the locale or the keyboard's layout.
- **A window that takes its keys raw leaves its own commands' to its
  menus.** The kit holds back only keys that are held with Alt and bound in
  that window. In raw mode Terminal sends any other Alt character as
  terminals do, after an ESC.
- **Terminal's Cut, Copy, Paste and Send have keys**: Alt-X, Alt-C, Alt-V
  and Alt-Enter, and its New window and Close Alt-N and Alt-W. Control-C
  stays the program's. Copy was called Snarf: a command has one name in
  every program.
- **Moving and erasing by words stay on Control**, with the arrows,
  Backspace and Delete, in fields and text areas. They move the caret and
  are no menu's command.
- **Tracker's Move to Trash is Delete, and Rename Alt-E.** Function keys are
  the user's.

## The cost

A program in a terminal that wants Alt-X, C, V, N, W, Enter, Escape or Shift-/ for itself doesn't
get it. A setting that gives a terminal every Alt key is left until someone
needs it. Hands that know Control-C from other desktops have to learn Alt.

## Pages

uicore(2), kit(2), terminal(1), tracker(4), preferences(4), inspector(4),
about(4) and chords(4) changed with the code.
