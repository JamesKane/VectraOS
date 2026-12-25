# D233. Tiling a window is zooming it to a part of the screen (2026-12-25, decided by the owner; built)

In a `space` workspace a window could be zoomed or placed by hand, and
nothing between (G17 in `docs/design/hig.md`). It can now be tiled to a
part of the screen from the window menu.

## Decided

- **Eleven parts:** halves left and right, thirds, two thirds left and right,
  and quarters. Two thirds are there because a window in one third needs a
  partner.
- **The menu calls it Tile,** the word people look for. It is dimmed in a
  workspace whose mode is `tile`, where a layout places the windows.
- **Super-Left and Super-Right** tile to the halves, and put the window back
  when pressed again. The other parts have no chord until the user gives
  them one. Chord names gain the four arrows.
- **Dragging to the screen's edge comes later:** it needs an outline that
  Radharc draws, and the edges depend on where Deskbar may be (G16).

## How

- **It is zoom's state with a part.** The parts are of the area zoom fills,
  so a tile keeps clear of the menu bars' strip and Deskbar, goes back to
  the same saved frame, and follows the screen, the scale and the strip by
  the same code.
- **The state ends when the user moves or resizes the window.** For zoom it
  never did: a zoomed window dragged away jumped back at the next change of
  the screen. Dragged by its tab, a window now has its old size back.
- **A part that a window's least size doesn't fit is refused,** not
  overflowed.
- An app's next window opens where its last one was before it was zoomed or
  tiled, not at the part's size.

## Rejected

- **Top and bottom halves,** until a screen stood upright is in use: the menu
  is long already.
- **Neighbours that resize together, and gaps.** Windows that know of each
  other are a layout's, which `tile` workspaces have.
- **A verb for programs.** An app doesn't tile itself.

## Pages

radharc(4) and chords(4) changed with the code. This amends D230's "Left
out" and D116's default chords.
