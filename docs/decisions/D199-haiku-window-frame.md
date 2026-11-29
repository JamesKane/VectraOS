# D199. A window's frame is Haiku's default decorator's: a 5 px bevelled border outside the content with the tab on it, boxes 16 square, 22 px of the border grabbed at a corner and every edge resizes, zoom leaves a panel its corner, a window may say it is not resizable, not zoomable or how small it may be (RadharcIPC 13), and the trusted prompt scales and has a default button (2026-11-29, the owner chose Haiku's frame after the HIG audit; amends D24)

D24's storyboard had a window frame of a 1 px outline and 3 px of
padding, and a 12 px grip hidden inside the content. The HIG audit
(`docs/design/hig-audit.md`, WF1 to WF8, DL1 to DL3, FB5) found rc and the
console looking frameless, nothing showing where a window can be
resized, a press in a client's corner starting a resize, zoom hiding what
Deskbar covers, and a trusted prompt built in literal pixels. The owner
chose Haiku's default decorator (`haiku/src/servers/app/decorator/`, MIT)
as the frame.

## The decision

- **The frame, in the themes.** The sizes are the themes' `window.*`
  parts, in logical pixels, snapped to device pixels, in both shipped
  themes; no code names them.

  | Part | Value | Haiku's |
  |---|---|---|
  | `window.body` `border` | 5 | `TabDecorator.cpp:243-266`, titled look `fBorderWidth = 5` |
  | `window.tab` `padding` | 3, 5, 3, 5 (tab 24 at 13 px type) | `TabDecorator.cpp:371-373`, the font's height plus `1.4 x border` |
  | `window.tab.widget` `size` | 16 | `_GetButtonSizeAndOffset`, `TabDecorator.cpp:966-983`, `tab - 2 x offset + inset` |
  | `window.grip` `size` | 22 | `kBorderResizeLength`, `TabDecorator.cpp:59` |

  The border is drawn in five shades, lit from the top left, the
  outermost pixel at the bottom and right the darkest
  (`DefaultDecorator.cpp:206-280`, `:147-170`), with two marks across it at
  the grip's length from the bottom right corner (`:395-425`). The
  boxes are bevelled buttons with a gradient and Be's marks in them
  (`:711-737`). The 18 px knob of Haiku's document look is not used: a
  window here has the titled look's marks.
- **Outside, on.** The border lies outside the content, and the tab sits
  on the border, so the content starts at the frame's top plus the tab's
  height plus the border. Nothing of a client is under the tab or the
  border (rio's first half line, RC1, is its own text scroll, not the
  frame).
- **Resizing.** Every edge of the border resizes, and the border within a
  grip's length of a corner moves both edges. The grab area is the
  border only, never the content: a press in a client's corner is the
  client's. The left and top edges move the content's corner when the
  button is let go. The cursor says which: arrow, left-right, up-down,
  and the two diagonals, one sheet of cursors in one texture, so that
  the CPU and GPU renderers draw it as they did.
- **Zoom** takes the screen less each panel in it, the larger of what
  lies beside, above and below the panel, inside the window's own frame
  and no smaller than the window's least.
- **Window flags, RadharcIPC 13.** `Window.setLimits(flags, minWidth,
  minHeight)`, since 13: flag 1 not resizable (no edge grabs, the
  cursor stays an arrow), flag 2 not zoomable (no zoom box, zoom does
  nothing), a least size for resizing and zoom, and a window smaller
  than it is made as large. A window that never calls it is as before;
  an older Radharc refuses the call and the SDK ignores the refusal.
  Appended after `setPresentMode`, as D184 did: every protocol of the
  library is version 13 in its baseline and page.
- **The trusted prompt** (DL1 to DL3). Its lengths are cells' worth times
  a scale from the screen's width (one per 1920 px, 1 to 3), its text
  the 8 by 16 face's pixels at that scale, its seal unchanged. It names
  the app, the asker only where it is not the app (`mail (from
  factotum)`), and what it asks for in words (`wants to use shortcuts`).
  Its buttons are verbs, and the default, ringed and answered by Return,
  is Deny for a question that asks leave, the one answer where the user
  types a key or chooses a file. The prompt stays drawn in colours of its
  own (D111).

## What it replaces

D24's 1 px plus 3 px band, the hidden 12 px grip, the one arrow, and
Return doing nothing on a confirm.

## Not done

WF6 (a double click on the tab hides the window) and WF8 (a shadow, which
needs alpha in the scene, D110) are not in this change.
