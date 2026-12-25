# D230. The window menu is Radharc's (2026-12-25, decided by the owner; built)

Hiding, zooming and sending a window to a workspace were gestures or Super
chords, and nothing on the screen listed them (G6 in `docs/design/hig.md`).
They get a menu: the right button on a window's tab or border, or Super-W.

## Decided

- **Radharc draws it and works it,** with UICore's own menu, so there is one
  menu code. Its levels are popups of the window, as a program's are.
- **Its items** are Hide, Zoom, Move to workspace, Send to back and Close.
  Each comes out as a line of `ctl`'s words, so a script, a chord and the menu
  do the same thing in the same place.
- **New verbs and chords:** `menu`, `hide`, `zoom`, `back` and `close`;
  Super-W, Super-M, Super-Z and Super-B. Close has no chord: it has only the
  menu, the close box and the app's own.
- **It prints the chords the user has,** from Settings' `Chords`, and only
  those that a holder of `shortcuts` holds.

## Rejected

- **Deskbar draws it.** Its popup would get no keys unless the focus left the
  window it is about, it would need a new event, and it would be gone while
  Deskbar restarts.
- **The window's own program draws it.** A program that has hung, or one that
  doesn't use the kit, would have none, and those need it most.

## Left out

Stacking and tiling to halves, thirds and quarters (G17) wait for the
mechanism they need.

## Pages

radharc(4), chords(4) and uicore(2) changed with the code.
