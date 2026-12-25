# D231. The menu bar's place is a setting, and the program draws it in either (2026-12-25, decided by the owner; built)

Where the menu bar is, in each window or at the top of the screen, is the
user's preference and nothing else (G19 in `docs/design/hig.md`). An app
declares its menus once and can't tell which was chosen.

## Decided

- **The program draws its bar in both places,** with the kit's one menu bar:
  the same menus, keys and search. At the top of the screen it is a surface of
  the window's that Radharc places, sizes and shows only while the window has
  the focus. The program chooses none of that.
- **Every output keeps the strip.** The bar is on the output that holds the
  focused window, at that window's scale, and the other strips are empty.
- **A window with no menus leaves the strip empty.** It never shows another
  program's menus, nor Radharc's window menu.
- **A fullscreen window has its bar in its content,** as it does now.
- **The setting** is `Appearance:MenuBar`, `window` or `screen`, and `window`
  unless the user says otherwise. Radharc tells each window its place, so no
  program reads Settings for it.

## How

- In the scene a bar is a popup with a place of its own, so whatever leaves
  popups out leaves bars out. Radharc keeps its last present: a change of
  focus swaps bars in one frame, with no empty bar between.
- In the kit the bar is laid out far above the window, in the same frame. One
  UI has the keys and the menus, whichever surface shows them.
- The protocol gains `acceptMenuBarPlace`, `menuBarPlace` and `openMenuBar`
  (version 19).

## Rejected

- **Radharc draws the menus from data.** Menus are built as they open, dim by
  the focused field and search themselves: all of that would need a wire form
  and a second drawer. It would have opened for a hung program, but not done
  anything there; the window menu does (D230).
- **A program of the shell draws them.** The same, and it would have no keys
  without taking the focus.

## What it costs

A bar is a strip's width of pixels, twice, for each window that has menus:
about 0.25 MB a window at 1280 across, and 2 MB on a 4K screen at 300%. It is
nothing in the default place.

## Pages

radharc(4), radharc-window(5), sdk(2), uicore(2), kit(2), settings(2),
preferences(4) and deskbar(4) changed with the code.
