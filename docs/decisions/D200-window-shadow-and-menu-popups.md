# D200. A window's shadow is the theme's `window.shadow` part, drawn into the frame's image under the frame and blended like the glow; each level of a cascaded menu is a popup of its own and a menu takes Be's keys; a panel is placed where it asks (2026-11-29, closes the HIG audit's WF8, MN4 and DB3; amends D110)

The HIG audit (`docs/design/hig-audit.md`) left three things open after
D199: windows sat flat on the desk (WF8, whose storyboard has two drop
shadows), a cascaded menu's popup was the bounding box of all its levels so
that chrome showed in the gap between a submenu and its parent (MN4), and
`Scene.place` held a panel a tab's height below the top, so Deskbar moved
itself into its corner with `windows.move` (DB3).

## A window's shadow

- **It is a theme part,** `window.shadow`, in the sizes the themes give it,
  in logical pixels, snapped to device pixels, as the frame's parts are
  (D199): `shadow=` a colour whose alpha is how dark it is,
  `shadowoffset=x,y` and `blur=`, the keys of the materials every part
  already has (D109). A theme with no such part, or with `shadow=none`,
  gives windows none, and no room for one.

  | Theme | colour | offset | blur |
  |---|---|---|---|
  | Platinum Indigo | black at 44% (`0x00000070`) | 2, 3 | 7 |
  | Neon Tab | black at 75% (`0x000000c0`) | 2, 3 | 8 |
  | both, high contrast | none | | |

  Down and to the right: the light is at the top left (D24). Haiku's
  default decorator has no drop shadow (D199's source); D24's storyboard
  asks for depth, and the owner's order for this change was a soft shadow
  below and right.
- **It is drawn into the frame's image,** under the frame, by UICore's
  `Chrome.window`: the shape of the window's body (not the tab) moved by the
  offset, solid inside it and fading over the blur past its edge, the glow's
  falloff (`Render.swift`: the square of the distance's fraction). The
  frame's image already has alpha: it is drawn over black and over white,
  and what shows through is its alpha (`Frames.swift`'s `matte`), so the
  shadow is premultiplied black with a coverage like the glow's, and the
  nine-slicing of a frame to its window's size carries it.
- **The room.** The image reaches past the frame on every side by the
  larger of the glow and the shadow's reach (the farther offset plus the
  blur), which is `painted`, so damage, the visible regions and the GPU's
  strips all cover it. Neither the offset nor the blur is clipped.
- **What D110 says, and what changes in it.** D110's composition rules
  stand: pixels are 8-bit sRGB, a blend is done in linear light through the
  tables, an opaque copy is a copy. The shadow adds one thing: a window's
  frame is alpha, so a window blends its shadow over what is below it *at
  its own place in the stack*. The scene draws windows from the bottom, each
  over what the ones before drew in its region, so a window above another
  throws its shadow on it, on the lower window's content as on the desk, and
  never the other way. A window's own opacity still waits for a client that
  needs it (D110). The audit's "needs alpha composition in the scene" was
  already met by the glow (the neon theme's focused edge); what was missing
  was a part to say it, and the frame's room. `Decorations.swift`'s "the
  scene composes no alpha yet" meant its colours: they are the scene's own
  frame, for a window with none of the theme's.
- **Both renderers.** The CPU's composer and the GPU's draw the same
  quads: the frame's image, premultiplied, where the theme's frame is, as
  they drew a glow. A pixel test reads the composed screen through
  `pixel`: one just outside a window's bottom right frame is darker than the
  desk, one far away is the desk.
- **Direct scanout.** It shows the renderer's own targets with nothing
  copied; the frame, the shadow with it, is in what the renderer draws, so
  nothing changes. A window has no scanout of its own, and a shadowed
  window that is not the top fullscreen surface is composed, as before. A
  fullscreen window, the desktop, a panel and a popup have no frame and so
  no shadow.
- **A frame narrower than its template** (a tab and two corners wide, 160
  or so pixels) lost its right border and its room beyond: the nine-slicing
  chose the template's own columns for the right band. The right band is
  now the image's last columns whatever the width, and the left part is cut
  where they meet. It was seen as an opaque body where the shadow belonged.

## One popup for each level of a menu

- `UI.overlayAreas` is an area for each overlay that no other holds, in the
  order built: a menu level is an overlay each (`menuLevel`), the first level
  first. `overlayArea`, the one rectangle round all of them, stays.
- Kit's platform opens a popup for each area, the first level first so that
  each level is above the one before it (a popup is above its owner's other
  popups by being opened after them, `insertOnTop`), moves each as its area
  moves (`setPopupArea`, with its first present of the new size), and
  closes the last ones when levels close. The ground beside a submenu, above
  its top or below its bottom, is then the owner's window or the desk, never
  the chrome fill the bounding box showed. Radharc allows a window several
  popups already; nothing in the protocol changes.
- **Cascading, closing and keys are Be's** (`BMenu`, `Menu.cpp`:
  `KeyDown`, `_NextItem`; MIT). A submenu opens by the pointer resting on
  its item and closes when it rests on another, or on a dimmed item; a press
  outside every level closes the menu; Escape closes it all. Up and Down move the
  selection through the open level, wrapping and passing dimmed items (from
  none, Down takes the first and Up the last); Right opens the selected
  item's submenu and selects its first item, and at a bar's menu, with no
  submenu to open, goes to the bar's next menu; Left closes the deepest
  submenu, its item staying selected, and at a bar's menu goes to the
  previous one; Enter and Space choose the selected item or open its
  submenu. An open menu takes these keys whatever has the focus. A pointer
  at rest on an item doesn't undo them until it moves. Be's keyboard
  triggers (an underlined letter) are not done: the audit has no entry for
  them.

## A panel is placed where it asks

`Scene.place` keeps a window where its tab can be grabbed (a tab's height of
it on screen). A panel (D199's "undecorated, above every window") has no
tab, so it is kept on the screen, as far as it fits, and no more: a panel
placed at y = 0 stays at 0, flush in its corner. Deskbar's own move into the
corner, which every frame compared its area with, is gone.

## What it replaces

The audit's WF8, MN4 and DB3 entries as open items; the single popup that
held all of a menu's levels; the `windows.move` Deskbar made to undo `place`.

## Not done

A shadow that follows focus (a stronger one for the focused window; both
look the same, as D199's frame does), a shadow on a menu's levels beyond the
solid one `menu` already has, and a window's own opacity (D110). Tiled
windows have the shadow like any other, over the windows beside them.
