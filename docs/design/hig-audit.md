# The desktop against the BeOS and Haiku guidelines: defect list

Audit of 2026-11-29. D24 says the look is after the 1990s and early 2000s
HIGs, BeOS above all. This is the desktop (Radharc's frames, Deskbar,
Tracker, rio, Kit and UICore, the two themes) measured against those
guidelines, one numbered defect to an entry. Nothing is fixed here; the
owner picks from the list.

## Status, 2026-11-29

Fixed on main (the merges at 2c485d4a, gated together: brimstone's
amd64 and arm64 and the board's board-test):

- **Window frame and tab:** WF1 to WF7 (Haiku's frame, D199).
- **Deskbar and menus:** DB1 to DB7, MN1 to MN5.
- **Kit controls:** KC1 to KC7.
- **Tracker:** TR1, TR2.
- **rc and rio:** RC1 to RC3.
- **Dialogs and the trusted prompt:** DL1 to DL3.
- **Text and language:** TL1 to TL4.
- **Functional bugs:** FB1 to FB5. FB4 was not seen again after the EL0
  wfe fix.

Fixed on its branch (D200), for the gate:

- **WF8, a window's shadow:** the theme's `window.shadow` part, drawn
  into the frame's image (the scene already blended alpha: the glow);
  both themes, off in high contrast.
- **Cascaded menus (MN4's second half):** a popup for each level, so
  the ground between a submenu and its parent is the desk or the
  owner's window; Be's keys in menus.
- **Deskbar's corner (DB3):** `Scene.place` keeps a panel on the screen,
  not a tab's height down, and Deskbar no longer moves itself.

Open:

- **SC1 to SC4, scales and the board's mode** (section 10): Radharc has
  no per-output scale, so D24's 100% to 300% can't be shown; at the
  board's 1920x1080 the UI is two thirds of the storyboard's size, and
  windows cluster at the top left.

DB7 is fixed: a manifest's `icon` names an icon file (icon(6)) in bootfs
or in a volume app's own directory, the launcher lists it with the app,
and Deskbar draws it in the running list and the menu; Tracker, rio,
Inspector, Guide and the preference apps have theirs, and an app with none
keeps the cube. The count was already gone.

## How to read it

**Severity.** *Broken*: something is missing, clipped or unreadable, so the
screen is plainly wrong. *Wrong*: it works but breaks a rule that the
references state. *Polish*: it works and is allowed, but a Be or Haiku
desktop does it better.

**Fix size**, a rough guess for one engineer who knows the code. *S*: a
theme part, a string or a few lines, under a day. *M*: one component,
one to three days. *L*: a new mechanism or several components, a week or
more.

**References**, with the short names the entries use:

| Name | What | Where |
|---|---|---|
| HIG | The Haiku Human Interface Guidelines (MIT), cited by line of `index.xml` | `/Users/jkane/Projects/OS/haiku/docs/interface_guidelines/index.xml` |
| TabDecorator, DefaultDecorator | app_server's window decorator: border, tab, resize corner (MIT) | `haiku/src/servers/app/decorator/` |
| Menu, MenuItem, SeparatorItem | The Interface Kit's menus (MIT) | `haiku/src/kits/interface/` |
| BeControlLook | Haiku's own BeOS-look control drawing (MIT) | `haiku/src/add-ons/control_look/BeControlLook/BeControlLook.cpp` |
| Deskbar | Haiku's Deskbar (Open Tracker licence, Be Inc.: permissive, not GPL) | `haiku/src/apps/deskbar/` |
| Terminal | Haiku's Terminal (MIT) | `haiku/src/apps/terminal/` |
| Be Book | Be Inc.'s Interface Kit pages, `https://www.haiku-os.org/legacy-docs/bebook/BMenu.html`, `BWindow.html` and `BScrollView.html`, read on 2026-11-29 | web |
| Storyboard | `docs/design/storyboard/` (CSS at 1920 wide; the UI's logical pixel is 1280-based, so its sizes are 2/3 of the storyboard's) | repo |

No GPL or LGPL source was read. Every Haiku file used has an MIT header
except Deskbar's, which carries the Open Tracker licence (a permissive,
BSD-like grant). The Be Book is the Be Inc. documentation as hosted by
Haiku. The BeOS User's Guide was not looked for beyond that: the
Be Book pages and Haiku's source gave the sizes and behaviour asked for.
The Be Book pages give no pixel sizes; the exact ones are Haiku's
decorator, which implements BeOS's look.

**Where it was seen.** *Photo 1438* and *photo 1439* are the owner's
photos of the board (`/Users/jkane/Desktop/IMG_1438.jpeg`,
`IMG_1439.jpeg`). Every other picture is a screendump of this audit's own
capture, in `docs/design/hig-audit/`: the arm64 desktop image under QEMU at
1280x800, scale 1, Platinum Indigo. The scripts are in
`docs/design/hig-audit/capture/` (its `run.sh` header says how the image was
assembled and why). The tape residue on the board's screen is not a defect.

**Not defects: where D24 departs from BeOS on purpose.** These were
checked and left out unless an entry says they break a rule.

- Vector components that scale from 1080p to 4K, and Platinum Indigo's
  colours, Archivo and IBM Plex Mono, the accent knob.
- The yellow focused tab, the unfocused tab in the chrome grey, and tab
  corners rounded 5 px (the storyboard's `.tab`); Be's are square.
- Menus with a solid shadow down and to the right (`platinum-indigo:83`,
  "a menu that opens: square, its shadow solid"). Be's menus have none.
- Deskbar as a vertical panel at the top right, with gauges, workspace
  buttons and the clock inside it, instead of Be's Deskbar and its tray
  (D114). It is meant to sit in the corner; DB3 is about that.
- Radharc's window placement model: focus on press, raise on release,
  tiled workspaces with a zoom box that makes a window the master.
- The trusted prompt looks unlike an app window (D111). DL1 to DL3 are
  about how it is built, not about its being distinct.

## What the numbers are, in short

At scale 1 the logical pixel is the physical one. Haiku's decorator
(`TabDecorator.cpp:243-266`) gives a titled window a 5 px border, a floating
one 3 px, a bordered one 1 px, each times `max(fontSize / 12, 1)`; the tab
is `ceil(ascent + descent + 1.4 x border)` tall; the resize corner's
hit area is 22 px square (`kBorderResizeLength`, `:59`) and a document
window's knob 18 px (`kResizeKnobSize`, `:60`), both scaled the same. The
border is drawn in six shades (`DefaultDecorator.cpp:206-360`): light at
the top and left, dark at the bottom and right, the outer pixel darkest.
Be's menu items are padded `ceil(spacing x 2.3)` left, `ceil(spacing / 3)`
top and `ceil(spacing / 3 x 10)` right (`Menu.cpp:1569`), a separator is
2 px (a darker line over a lighter one, `SeparatorItem.cpp:63-98`), a
submenu's mark is a triangle two thirds of the item's height
(`MenuItem.cpp:805-823`), and a submenu opens at the item's right-top plus
(1, 1) (`Menu.cpp:2789-2808`).

VectraOS's: a 1 px border (`platinum-indigo:77`), an 18 px tab at 13 px
type (the storyboard's 27 px at 1920, so the tab is right), a 12 px
invisible grip inside the content (`Scene.swift:241-244`), and menu titles
with no padding or gap at all (MN1).

---

## 1. Window frame and tab

### WF1. A window's frame is one pixel: rc and the console look frameless
- **Severity:** broken. **Fix:** M.
- **Seen:** photo 1438 and 1439 (the rc window has no frame to speak of; the
  console's dark body has none at all); `rc-time.png`, `zoom-corner.png`,
  `console-800x600.png`. The owner's note: "rc is missing a frame", and
  "the console window has a tab but no frame".
- **Rule:** the window looks: titled windows have a thick border (Be Book,
  BWindow, "window looks": `B_TITLED_WINDOW_LOOK` "Thick"). Shared
  controls keep one look so a surface reads as a surface (HIG
  `index.xml:397-418`).
- **BeOS/Haiku:** a 5 px border times `fontSize / 12`, drawn in six
  shades with a light top and left and a dark bottom and right
  (`TabDecorator.cpp:243-266`, `DefaultDecorator.cpp:206-360`). The
  storyboard's frame is the same idea: `.frame` is a 1 px outline, 3 px of
  padding and an inset 1 px light and dark bevel
  (`Main.dc.html`, `.frame`), about 5 px with a drop shadow around the
  window (`.win`).
- **Code:** `ui/theme/themes/platinum-indigo:77` (`window.body border=1`,
  padding 3 that no real window uses); `ui/core/lib/Chrome.swift:569-621`
  (`windowMetrics`, `window`: only `body.border`);
  `services/radharc/lib/Frames.swift` (the nine slices, `band` =
  glow + border + 16); `services/radharc/lib/Scene.swift:319` and
  `:1367-1372` (the scene's own border); `Decorations.swift:46` (the edge
  colour is `outline` 0x2b2618, which on the console's near-black body
  does not show).
- **Fix:** give the body a drawn frame band (border plus the 3 px padding),
  bevelled, and move the content in by it; the 24 uses of
  `Scene.border` and `Scene.tabHeight` in `Scene.swift` (placement, snap,
  zoom, hit tests) then take the window's own `border`.

### WF2. No resize knob, and nothing shows where a window can be grabbed
- **Severity:** broken. **Fix:** M.
- **Seen:** `zoom-corner.png` (the corner of rc: a plain 1 px edge and the
  arrow); `rc-resized.png` (it does resize, from nothing visible). The
  owner's note: "no mouse-allowance visualizations on the corners: resize
  knobs, the areas a window can be grabbed by".
- **Rule:** a control that can be dragged must look as if it can
  ("buttons that do not look like you can click on them", HIG
  `index.xml:410-418`); resizable windows say so (Be Book, BWindow: "draggable
  resize box", "smaller resize corner").
- **BeOS/Haiku:** a titled window marks the corner with two short lines
  across the border, 22 px (x font/12) from the bottom-right corner
  (`DefaultDecorator.cpp:395-425`; the area is `TabDecorator.cpp:59`,
  `:166-170`); a document window draws an 18 px knob with a grip of dots
  (`:60`, `:296`, `DefaultDecorator.cpp:440-481`).
- **Code:** nothing draws it. `Scene.swift:241-244` gives the grip as a
  12 x 12 rectangle inside the content corner, used only by the hit test
  (`:852-861`) and the drag (`:928-931`).
- **Fix:** draw the corner marks into the frame template (`Frames.swift`)
  and widen the hit area to Haiku's 22 px; the marks belong to the frame
  band WF1 adds.

### WF3. The grab area is inside the content, the only edge is the corner, and the pointer doesn't say so
- **Severity:** wrong. **Fix:** M.
- **Seen:** `rc-resized.png`; pointer is the one arrow everywhere.
- **Rule:** the same as WF2; and "teeny controls slow users down" (HIG
  `index.xml:644-671`, Fitts).
- **BeOS/Haiku:** the right border, the bottom border and the corner are
  three regions (`TabDecorator.cpp:150-163`, `REGION_RIGHT_BORDER`,
  `REGION_BOTTOM_BORDER`, `REGION_RIGHT_BOTTOM_CORNER`); a click on a
  border never reaches the content.
- **Code:** `Scene.swift:241-244` is a rectangle over the content's last
  12 px, so a click on a client's own corner (a scrollbar's end, a status
  text) starts a resize; the right and bottom edges do nothing
  (`:852-861`); one arrow shape (`:1174-1184`).
- **Fix:** hit regions on the border band (after WF1), a cursor per
  region.

### WF4. A window can't say it is not resizable, not zoomable, or how small it may go
- **Severity:** wrong. **Fix:** M.
- **Seen:** `appearance.png`: a small settings window with a zoom box and
  a resizable frame; `Scene.swift:929` clamps every window to 64 x 32.
- **Rule:** "Utility windows ... should not allow zooming even though
  they should allow resizing"; the initial size is the minimum
  (`SetSizeLimits`) (HIG `index.xml:1501-1572`); Be Book, BWindow:
  `B_NOT_RESIZABLE`, `B_NOT_ZOOMABLE`, `B_NOT_MINIMIZABLE`,
  `B_NOT_CLOSABLE`.
- **Code:** `services/radharc/lib/Protocol.swift` has no flags or limits
  for a window (searched: none); `Scene.swift:928-931`.
- **Fix:** a flags word and a size range in the window's open request.

### WF5. Zoom fills the screen under Deskbar
- **Severity:** wrong. **Fix:** S.
- **Seen:** `rc-zoomed.png`: the zoomed rc covers the whole screen and
  Deskbar floats over its text ("/bin/..." continues behind the panel).
- **Rule:** zoom is the smallest of the screen, the zoom limits and the
  size limits (Be Book, BWindow); a window should fit "the most sensible
  space" (HIG `index.xml:1530-1540`).
- **BeOS/Haiku:** the zoom rectangle is the screen less the Deskbar's
  frame when it sits in a corner.
- **Code:** `Scene.swift:514-538` (`zoom`): `width - 2 * border` by
  `height - top - border`, with the scene's tab height 20, not the
  window's own (`:530`).
- **Fix:** take the panel windows' frames out of the zoom area; use
  `SceneWindow.tabHeight`.

### WF6. Double-clicking the tab does not minimise
- **Severity:** wrong. **Fix:** S.
- **Seen:** by the code: `Scene.swift:852-861` and `:922` treat the tab
  as a drag handle only; a window is hidden only through Deskbar's "Hide
  all" (`Deskbar.swift:246-257`).
- **Rule:** Be Book, BWindow: "`B_NOT_MINIMIZABLE` stops double-clicking
  the title tab from hiding the window"; "the main window should allow
  minimizing" (HIG `index.xml:1552-1560`).
- **Code:** `Scene.swift:852-861` (no click count), `hide` at `:477`.
- **Fix:** a double click on the tab calls the scene's own `hide`.

### WF7. The close and zoom boxes are bare outlines
- **Severity:** polish. **Fix:** S.
- **Seen:** `zoom-tab.png`: a 1 px square and two overlapped squares, no
  face.
- **BeOS/Haiku:** the buttons are bitmaps with a bevel and a gradient
  (`DefaultDecorator.cpp:627-676`, `_GetBitmapForButton`); the storyboard's
  `.cbox` has a gradient, a highlight and a 2 px radius (`Main.dc.html`).
- **Code:** `Chrome.swift:527-550` (`beBox`: lines in `widget.ink`);
  `window.tab.widget` is not defined in Platinum Indigo, so the box's size
  and ink come from the base.
- **Fix:** a filled, bevelled box in the box's part.

### WF8. No shadow or depth around a window
- **Severity:** polish. **Fix:** L (it needs the scene to compose with alpha,
  D110).
- **Seen:** every screendump: windows sit flat on the desk. The
  storyboard's `.win` carries two drop shadows.
- **Code:** `Decorations.swift:41` ("the scene composes no alpha yet").
  This is a known limit, not an oversight, so it is last in its section.

---

## 2. Deskbar

Many of the entries below come from one cause: Platinum Indigo defines
only `deskbar` and `deskbar.row` (`platinum-indigo:108-109`), and nothing
in the code uses `deskbar.row`. The parts Deskbar asks for
(`deskbar.menu`, `.menu.text`, `.rule`, `.tray`, `.clock`, `.app`,
`.app.text`, `.app.on`, `.app.count`, `gauge`, `gauge.value`,
`gauge.bar`) are only in `neon-tab` (`:108-156`). A part that isn't
defined takes its nearest dotted parent (`ui/theme/lib/Resolve.swift:255-276`):
here `deskbar` (fill, a 1 px outline, a raised bevel, no padding) or
`default`. So every row of the panel is a bordered, unpadded box.

### DB1. The panel's contents touch its border and are clipped
- **Severity:** broken. **Fix:** S.
- **Seen:** photo 1438 ("20:0", "39%", "p99 0.0" cut at the right edge);
  photo 1439; `zoom-deskbar-idle.png` (workspace letters, "CPU", "PACING"
  against the left edge; "00:00", "0%", "p99 4.3", the counts against the
  right). The owner's note: "Deskbar crowds its borders".
- **Rule:** "Leave sufficient padding around them" (HIG `index.xml:1738`).
- **BeOS/Haiku:** the tray pads by half an item spacing
  (`StatusView.h:53-54`, `kTrayPadding = B_USE_HALF_ITEM_SPACING`) and
  sizes the clock to its text (`TimeView.cpp:189-205`); the storyboard's
  rows are `padding: 0 10px; height: 30px` with a light line above and a
  dark one below (`.dbrow`), 6.7 and 20 px at this scale.
- **Code:** `platinum-indigo:108-109` (the parts above are missing);
  `Deskbar.swift:341-405` (the rows); `Deskbar.swift:128-130` (the clock's
  width is that of "12:00 PM", though the digits are Radharc's:
  `Scene.swift:1411-1433`, drawn right-aligned into the cell, to its edge).
- **Fix:** define the Deskbar parts in Platinum Indigo with the
  storyboard's padding.

### DB2. The gauges' bars are never drawn
- **Severity:** broken. **Fix:** S.
- **Seen:** `zoom-deskbar-idle.png`: "CPU 0%" and "PACING p99 4.3" with
  no bar between name and value.
- **Rule:** feedback in a form the user can read at a glance (HIG
  `index.xml:221-245`).
- **Code:** `Deskbar.swift:455-457` takes the bar's height from
  `gauge.bar`'s *top padding*; Platinum Indigo has no `gauge.bar`, so it is 0.
  (`neon-tab:154` sets it.) The storyboard's gauges are bars on a green LCD
  well (`Main.dc.html`, `.lcd`).
- **Fix:** define `gauge`, `gauge.bar`, `gauge.value`; better, make the bar's
  height a field of its own.

### DB3. The panel floats off the corner
- **Severity:** wrong. **Fix:** S.
- **Seen:** `deskbar-idle.png`: 15 px of desk above and to the right of the
  panel; photo 1439.
- **Rule:** "The easiest places for a user to click are the four corners
  ... The Deskbar is in one corner of the screen for this reason" (HIG
  `index.xml:644-660`).
- **BeOS/Haiku:** flush in the corner. The storyboard's `.db` is
  `top: 0; right: 0` with a border on its inner sides only.
- **Code:** `shell/deskbar/Main.swift:313` (`margin = cqw(1.2)`) and
  `:314` (opened at `(screenWidth - width - margin, margin)`); the
  panel's width is a fixed `cqw(15)` (`:289`, `:313`), not the width of its
  content (Be: `ResizeToPreferred`, HIG `index.xml:1738`).
- **Fix:** open at (screen width - width, 0), no outer margin.

### DB4. The VECTRAOS menu opens over the panel, inside it
- **Severity:** wrong. **Fix:** M.
- **Seen:** `deskbar-menu.png`, `zoom-deskbar-menu.png`: the menu hides the
  workspace row, the clock and the gauges, whose letters and readings
  peek out on both sides ("S", "C", "P" at the left, "00:00", "0%",
  "99 4.5" at the right); photo 1439 and the owner's note, "the menu
  opens over the panel and runs past its edge".
- **BeOS/Haiku:** the menu opens beside the bar, never over it:
  `TDeskbarMenu::ScreenLocation` (`DeskbarMenu.cpp:398-419`) puts the menu
  at the bar's left edge minus its own width on a right-hand vertical bar
  (`rect.LeftTop() - BPoint(Bounds().Width(), 0) + BPoint(0, 3)`) and
  at the right otherwise. A menu is a window of its own, as wide as its
  items (`Menu.cpp:2733-2750`).
- **Code:** `Deskbar.swift:411` (`c.ui.menu(... at: (cq(0.4), below)`):
  the menu is drawn inside the panel's window, so the panel grows to fit it
  (`:304-329`, `Main.swift:286-289`) and can never be wider than
  `cqw(15)` (192 px); `Actions.swift:363-373` makes a menu at least `cqw(12)`
  wide, wider for a long label, which then is clipped by the window.
- **Fix:** a popup window (Radharc has them: `SceneWindow.popupOf`,
  `Scene.swift:171`, undecorated and hit-tested with its owner) placed to
  the left of the panel.

### DB5. The app list is every program that declared `app`
- **Severity:** wrong. **Fix:** S to M.
- **Seen:** photo 1439: gpu-test, loinnir-test, vulkan-test, gl-test,
  MinimalHot, PeerBench, Inspector, Guide, Minimal, ComposeCPU, Twenty,
  compose-test, vulkan-present, glmark2, vkmark, inspector-vol,
  glmark2-vol, vkmark-vol; then Preferences. (`deskbar-menu.png` shows the
  QEMU image's shorter list.)
- **Rule:** "Good software does not expose its implementation" (HIG
  `index.xml:179-190`); "Use everyday language" (`:152-178`); names in
  sentence case (`:915-925`).
- **BeOS/Haiku:** the Be menu holds a few fixed entries, the three Recent
  submenus, and the user's own links; it does not list every program in the
  system (`DeskbarMenu.cpp:160-206`), so no test or benchmark is in it.
- **Code:** each `app NAME` line in a manifest is a menu entry:
  `drivers/gpu/tests/native/gpu-test.manifest:7`,
  `graphics/loinnir/tests/native/loinnir-test-board.manifest:8`,
  `user/tier1/vulkan-test-board.manifest:8`, `gl-test-board.manifest:6`,
  `vulkan-present-board.manifest:6`, `ports/glmark2/glmark2.manifest:6`,
  `ports/vkmark/vkmark.manifest:6`,
  `services/radharc/tests/gpu/compose-test-*.manifest:8-9`,
  `services/radharc/tests/cpu/compose-cpu.manifest:6`,
  `shell/layouts/tests/board/twenty.manifest:7`,
  `shell/rio/tests/native/minimal.manifest:8`,
  `sdk/examples/minimal/hot/minimal-hot.manifest:7`,
  `tools/peer-bench/peer-bench.manifest:9`; the `-vol` ones come from the
  volume's `etc/launcher/apps` (D188). `Deskbar.swift:182` lists them in
  the launcher's order, unsorted.
- **Fix:** a manifest flag that keeps an app out of the menu (or a
  "Developer" submenu), sort the rest by name.

### DB6. The workspace buttons are four bare letters
- **Severity:** wrong. **Fix:** S (labels and chrome) to M (the
  storyboard's miniature layouts).
- **Seen:** `zoom-deskbar-idle.png`: "S S S S", the current one marked only
  by a style; no button edge, no number, no hint that S is "space" and T
  is "tile".
- **Rule:** controls that look like what they do (HIG `index.xml:410-418`);
  abbreviations only when "common and clear" (`:888-913`).
- **BeOS/Haiku:** BeOS had its Workspaces applet; the storyboard's `.wsp`
  is a 44 px thumbnail with a mode badge and a yellow outline on the
  current one (`Main.dc.html`).
- **Code:** `Deskbar.swift:357-365` (`deskbar.app.text`, 1.3 cqw wide,
  letter only).

### DB7. A running app's row is a generic icon, a name and an unlabelled count
- **Severity:** polish. **Fix:** S.
- **Seen:** `zoom-deskbar-idle.png` ("Tracker 0", "console 1", "rio 1"
  with a document or folder icon); photo 1438 (Tracker, console, rio,
  Inspector).
- **BeOS/Haiku:** the team menu shows the application's own icon and name;
  the windows are in its submenu (`TeamMenuItem.cpp`, `WindowMenu.cpp`). A
  count is not shown; a hidden or minimised window is.
- **Code:** `Deskbar.swift:462-471` (only Tracker, Terminal and Mail have
  icons); the count at `:398`.
- **Fix:** an icon per app (manifest `icon`), no count (the menu has the
  windows).

---

## 3. Menus and menu bars

The three parts that make a menu bar and a menu look right are missing
from Platinum Indigo, so each one takes a parent that draws a box. The
storyboard draws a menu bar by hand in its Kit frame
(`ui/core/lib/KitFrame.swift:26-37`), so the missing parts never showed.

### MN1. Menu bar titles have no spacing and each one is boxed
- **Severity:** broken. **Fix:** S.
- **Seen:** `zoom-menubar.png` ("FileEditView", "QueryEdit"),
  `find-query.png`, `tracker-folder.png`, `inspector.png` ("Inspector"
  touching the frame). The owner's note: "the menu bar doesn't offset, and
  has spacing issues".
- **Rule:** "Leave sufficient padding"; menu titles are separate targets
  (HIG `index.xml:1146-1160`).
- **BeOS/Haiku:** items are padded `ceil(spacing x 2.3)` left and
  `ceil(spacing / 3 x 10)` right (`Menu.cpp:1569`), and the bar is a plain
  fill with a light line along the top and left and a dark line along the
  bottom (`BeControlLook.cpp:809-835`), no box round a title. The
  storyboard's: `.menu{gap:18px; padding:0 10px; height:23px}` (12 px, 6.7
  px and 15 px at this scale).
- **Code:** `ui/core/lib/Menus.swift:73-103` builds the titles as
  `menubar.title` and `menubar.title.open` and a `menubar.rule`; neither
  Platinum Indigo nor the base defines them (`neon-tab:174-178` does), so each
  inherits `menubar` (`platinum-indigo:80`: a 1 px border, a gradient, no
  padding).
- **Fix:** define the three parts: padding `0,10,0,10`, no border, the
  gradient on the bar only.

### MN2. A menu's rows are separate boxes with their own shadows
- **Severity:** wrong. **Fix:** S.
- **Seen:** photo 1439 ("each Deskbar menu item is drawn as a separate
  raised button", "the items' left edges step out unevenly"),
  `deskbar-menu.png`, `zoom-deskbar-menu.png`,
  `deskbar-preferences-submenu.png`, `deskbar-app-menu.png`.
- **Rule:** raised means it can be pressed, inset holds data (D24); a menu
  item is not a button.
- **BeOS/Haiku:** the item background is one flat fill, drawn only for the
  highlighted item (`BeControlLook.cpp:955-968`, `MenuItem.cpp:454-460`).
- **Code:** `ui/core/lib/Actions.swift:407` opens each row as `menu.row`
  (`menu.row.hot` when lit). Neither is defined in Platinum Indigo or the
  base, so each inherits `menu` (`platinum-indigo:83`: fill, a 1 px ink
  border, a 3 px solid shadow down and to the right). The shadows of
  neighbouring rows overlap the next row's left edge, which is the
  stepping the owner saw. This hits every Kit menu (Tracker's, Guide's,
  the context menus), not only Deskbar's.
- **Fix:** `part=menu.row fill=none stroke=none border=0 shadow=none` and
  `menu.row.hot`'s fill and ink, as `neon-tab:170-171` does.

### MN3. A menu's groups are not separated
- **Severity:** wrong. **Fix:** S, with MN2.
- **Seen:** photo 1439; `zoom-deskbar-menu.png`: where a group ends there is
  only a thicker dark band, the same as the rows' own outlines.
- **Rule:** "Use a separator item between each item group" (HIG
  `index.xml:1175-1195`); Be Book, BMenu: `AddSeparatorItem`.
- **BeOS/Haiku:** 2 px: a darker line over a lighter one, inset 1 px from
  each side, in a row four pixels or `0.8 x fontSize` tall
  (`SeparatorItem.cpp:63-98`).
- **Code:** `Actions.swift:400-402` draws `menu.rule` as 1 px
  (`platinum-indigo:86`) in the middle of boxed rows (MN2), so it can't be
  seen.
- **Fix:** with MN2 the 1 px rule shows; a lighter second line would match Be.

### MN4. Deskbar's submenus are marked "→" in the label and replace their parent
- **Severity:** wrong. **Fix:** S to M.
- **Seen:** photo 1439 ("Recent documents →", "Recent folders →", "Recent
  applications →", "Preferences →"); `deskbar-recent-submenu.png`,
  `deskbar-preferences-submenu.png`: choosing one swaps the whole menu for
  the submenu, and the parent is gone.
- **Rule:** a submenu is marked with a triangle that points to where it
  opens, and opens beside the item (Be: `MenuItem.cpp:805-823`,
  `Menu.cpp:2789-2808`; HIG `index.xml:1202-1208` on submenus). Haiku's own Be menu puts a
  separator before and after its three Recent submenus
  (`DeskbarMenu.cpp:160-204`).
- **Code:** `Deskbar.swift:161-164` and `:220` put the arrow into the label
  and `open = .recent(kind)` into the action; UICore has real submenus
  (`Menus.swift:57-60`, `MenuItem.submenu`; cascade at `Actions.swift:302-345`,
  the triangle drawn at `:416-423`), which Tracker's File and Edit menus use.
  The reason in the source ("a submenu takes the menu's place") is DB4:
  the menu lives in the panel.
- **Fix:** `MenuItem.submenu` once the menu is a window of its own.

### MN5. The Inspector's one menu has only Quit
- **Severity:** polish. **Fix:** S.
- **Seen:** `inspector.png`: a bar with "Inspector", which holds "Quit
  Inspector" alone.
- **Rule:** the Program menu has About and Settings, and "Quit ... should be
  the bottom item in the menu and a separator should go above it" (HIG
  `index.xml:1257-1272`); a menu of one item is a button (`:1746`).
- **Code:** `shell/inspector/app/Inspector.swift:99,104`.

---

## 4. Tracker

Tracker's windows show MN1 (`tracker-folder.png`: "FileEditView"; the Find
window: "QueryEdit"), KC1 (cells without padding) and KC2 (the scrollbar over
the content), which are listed once, under Menus and Kit controls.

### TR1. Tracker shows its internals in its columns and status text
- **Severity:** wrong. **Fix:** S.
- **Seen:** `tracker-folder.png` (header "sys:type"), `find-query.png` and
  `tracker-folder.png` (the live query's status: `live · added "Recent" at
  journal seq 1187`; the root is called "Taisce").
- **Rule:** HIG `index.xml:179-190`; names in everyday words (`:152-178`).
- **BeOS/Haiku:** Tracker's columns are "Name, Size, Modified, Kind";
  a query's window says how many items match.
- **Code:** `shell/tracker/app/FolderWindow.swift:547-551` (status line,
  "Taisce · path"); the header names come from the attribute names.

### TR2. Desktop icon labels
- **Severity:** polish. **Fix:** S.
- **Seen:** photo 1438 ("board-test": a pale document glyph, its label in
  plain white over the desk).
- **BeOS/Haiku:** labels carry a shadow or a chip so they read on any
  desktop; the storyboard's `.desk .lbl` has a two-part text shadow and a
  blue chip when selected (`Main.dc.html`).
- **Code:** `Chrome.swift:625-634` (`desktopIcon`: the label is drawn
  with `desktop.icon`, no shadow); `platinum-indigo:71` for the selection
  only.

---

## 5. Kit controls

### KC1. Table cells have no padding: text and icons touch the frame
- **Severity:** broken. **Fix:** S.
- **Seen:** `inspector.png` ("bootfs", "console" flush with the frame at the
  left), `find-query.png` (icons flush at the left), photo 1438 and 1439.
- **Rule:** "Leave sufficient padding around them" (HIG `index.xml:1738`).
- **Code:** `ui/core/lib/Table.swift:89-119` draws cells as `table.cell`;
  neither Platinum Indigo nor the base defines `table.cell`, `table.rule` or
  `table.rule.row`, so a cell takes `table` (`fill=well font=mono`), which
  has no padding.
- **Fix:** `part=table.cell padding=0,8,0,8`.

### KC2. A scrollbar lies over the content and clips the last column
- **Severity:** broken. **Fix:** M.
- **Seen:** `zoom-inspector-pid.png` ("10", "16", "17": the last digits are
  under the bar); photo 1438 ("PID" values cut: "10", "18:", "19").
- **BeOS/Haiku:** BScrollView grows its frame to hold the target view,
  the bars and a border: the vertical bar goes beside the target's right
  side and the horizontal one along its bottom, and the target's place does
  not change (Be Book, BScrollView, read 2026-11-29). The bars never lie
  over the data.
- **Code:** `ui/core/lib/Widgets.swift:231-254` places the track and thumb at
  absolute offsets over the box (`at:`), reserving nothing;
  `shell/inspector/app/Inspector.swift:118-124` makes the name column the
  window's width less the others (so the sum equals the width, and the
  bar sits on the PID column); `TextArea.swift:158` has a `barRoom` of 1 cqw
  that the table doesn't.
- **Fix:** reserve the bar's width in the scroll box's content area.

### KC3. Numeric column headers are left of their numbers
- **Severity:** wrong. **Fix:** S.
- **Seen:** `inspector.png` ("CPU", "Memory" start where their cells'
  right-aligned numbers do not).
- **Rule:** a header sits over its data (consistency, HIG
  `index.xml:397-418`).
- **Code:** `Table.swift:62-70` (headers are left-aligned and not given
  `numeric`).

### KC4. A settings window has no inner margin and no groups
- **Severity:** wrong. **Fix:** S.
- **Seen:** `appearance.png`: "Theme", "High contrast" and "Accent" flush
  against the left frame, their buttons against the right; a large empty
  middle; `guide.png` (buttons against the tab's line).
- **Rule:** HIG settings design (`index.xml:1664-1693`: defaults, immediate
  changes, Defaults and Revert, which this window does have); control
  groups (`:1839`); the storyboard's frame pads its content by 3 px
  (`.frame`), which Platinum Indigo carries as `window.body padding=3`
  (`platinum-indigo:78`) and no app applies.
- **Code:** `Chrome.swift:620` returns the body's *inside* by `border`
  alone; `shell/preferences/` builds its rows without `group`
  (`platinum-indigo:97`, a grooved group).

### KC5. Choices are push buttons, and a switch is a button that says "Off"
- **Severity:** wrong. **Fix:** S.
- **Seen:** `appearance.png`: theme as two buttons, accent as three, "High
  contrast: Off" as a button.
- **Rule:** "Avoid using one button for opposite functions without
  appropriate feedback" (HIG `index.xml:1728-1764`); checkboxes for
  on and off (`:1766-1800`), radio buttons for one of several (`:1802-1838`).
- **Code:** `shell/preferences/` (`Appearance`), the `toggle` and `button`
  parts.

### KC6. Guide's Browse buttons show a missing-glyph box
- **Severity:** broken. **Fix:** S.
- **Seen:** `guide.png`: "▯ Browse" and "Browse ▯".
- **Code:** `shell/guide/app/GuideApp.swift:84,86` use ◀ and ▶, which
  Archivo does not have (the same limit `Actions.swift:416` notes for ▸,
  and draws a triangle by hand instead).
- **Fix:** draw them as a Kit arrow, or use words.

### KC7. A notice's text is cut off at its bottom edge
- **Severity:** broken. **Fix:** S.
- **Seen:** `deskbar-menu.png`, `deskbar-idle.png` is clean but the
  crashd notice in `deskbar-menu.png` shows "general at 0x...; record 1"
  with its descenders cut by the window's edge.
- **Code:** not traced (`shell/notices/`): the notice window's height seems
  not to be the height of its text. (It appeared because rio crashed at
  start in the capture's image: see FB4.) The seen fact is the cut text.

---

## 6. rc and rio

The rc window's missing frame is WF1.

### RC1. The first visible line is cut in half under the tab
- **Severity:** broken. **Fix:** S.
- **Seen:** photo 1438 and 1439 ("/bin/swift-async" half hidden at the
  top of rc); `rc-time.png` ("/bin/swift-hello"); `console-800x600.png` and
  `prompt-approval.png` (the console's first log line cut the same way).
  The owner's note: "rc's text scrolls up under its own tab".
- **BeOS/Haiku:** Terminal's size limits and window size are in whole
  character cells (`Terminal/TermWindow.cpp:1396`, `:1784`), so a
  scrolled terminal shows whole lines.
- **Code:** `ui/core/lib/TextArea.swift:326-328` keeps the caret in view by
  `scroll = caretY + lh - viewH`, which is not a multiple of a line's height
  when `viewH` is not; the box clips at its own top edge, and the 4 px of
  top padding (`platinum`/base `terminal`: `padding=4,6,4,6`) is drawn
  over rather than kept clear.
- **Fix:** round `scroll` to whole lines, and clip at the padding.

### RC2. rc has no scrollbar and its window isn't sized in cells
- **Severity:** wrong. **Fix:** M.
- **Seen:** `rc-time.png`, `rc-resized.png`: the text is longer than the
  window and no bar, no thumb. (Not checked whether one appears on
  hover.)
- **BeOS/Haiku:** the Terminal has a scroll view and resizes in cell steps
  (`TermWindow.cpp:1396-1408`).
- **Code:** `shell/rio/lib/Window.swift:117` uses the `textArea` with
  `terminal` and no size increment.

### RC3. The console is a log viewer with a tab
- **Severity:** polish. **Fix:** S.
- **Seen:** `console-800x600.png`: keys typed into the focused console
  window ("echo start deskbar") were taken and nothing happened or echoed;
  its text is the system log ("launcher:   bootfs running restarts 0").
- **Rule:** feedback (HIG `index.xml:221-245`); no implementation on
  show (`:179-190`).
- **Code:** `console` (D75): "console: in a window of Radharc's".

---

## 7. Dialogs and the trusted prompt

### DL1. The prompt is built in literal pixels, in the 8x16 bitmap font
- **Severity:** wrong. **Fix:** M.
- **Seen:** `prompt-approval.png`: a 448 px dialog, 28 px buttons, a black
  title strip with white bitmap text.
- **Rule:** D24: "one UI scale per output, 100% to 300%"; HIG: sizes
  "based on font sizes ... instead of hardcoded values"
  (`index.xml:397-418`).
- **Code:** `services/radharc/lib/Prompt.swift:203-206` (`width = 448`,
  `strip = 24`, `buttonHeight = 28`...), `:442-446` (colours),
  `:474` (8x16 cells). At 4K it would be a postage stamp. (The prompt is
  meant to look unlike an app, D111: that is about its style, not its
  size.)

### DL2. The question names services and processes
- **Severity:** wrong. **Fix:** S.
- **Seen:** `prompt-approval.png`: "chords, through radharc / asks to use
  service=shortcuts".
- **Rule:** HIG `index.xml:179-190` and `:849-875` (error and question
  text "in everyday words").
- **Code:** `Prompt.swift:225` (`app + ", through " + asker`), `:228`
  (`"asks to use " + q.shown`).

### DL3. No button is marked as the default
- **Severity:** polish. **Fix:** S.
- **Seen:** `prompt-approval.png`: Deny, Always and This session are alike.
- **Rule:** "make the least destructive of the most common choices the
  default" (HIG `index.xml:1638`). "Always" and "This session" are
  not verbs (`:1640-1644`).
- **Code:** `Prompt.swift:42-44`, `:485-487`.

---

## 8. Text and language

### TL1. Implementation names where the user reads names
- **Severity:** wrong. **Fix:** S.
- **Seen:** Deskbar's running apps "rio", "console" (photo 1438,
  `zoom-deskbar-idle.png`); window titles "rc", "console", "Find · query"
  (`find-query.png`); Appearance's "platinum-indigo" and "neon-tab"
  (`appearance.png`); Inspector's "paused: nobody at the desktop" and "/proc
  · once a second" (photo 1438); the prompt's "service=shortcuts".
- **Rule:** HIG `index.xml:179-190`; capitalization `:915-925`.
- **Code:** `Deskbar.swift:198-199` (an app's name is its service's);
  `shell/preferences/` (theme ids); `Inspector.swift:109`.

### TL2. Abbreviations and jargon in the gauges
- **Severity:** wrong. **Fix:** S.
- **Seen:** "PACING  p99 4.3" with no unit (photo 1438 and 1439,
  `zoom-deskbar-idle.png`); the headings in capitals.
- **Rule:** "Menus and button labels should never be abbreviated or contain
  an acronym" (HIG `index.xml:888-913`).
- **Code:** `shell/deskbar/app/Gauges.swift:47-50` (`p99`, microseconds as
  tenths of a millisecond); `Deskbar.swift:446`.

### TL3. A window is not named for the item that opened it
- **Severity:** wrong. **Fix:** S.
- **Seen:** "Find…" opens "Find · query" (`find-query.png`); "Guide" opens
  "Guide: Contents" (`guide.png`).
- **Rule:** "Windows which were opened from a menu item should have the
  same name as that of the menu item without the ellipsis" (HIG
  `index.xml:1511-1516`).
- **Code:** `shell/tracker/app/QueryWindow.swift` (the title);
  `shell/guide/app/GuideApp.swift`.

### TL4. The brand is in capitals
- **Severity:** polish. **Fix:** S.
- **Seen:** "VECTRAOS" at the top of Deskbar (photo 1438); the storyboard
  has "VectraOS" (`Main.dc.html`, the `aria-label="VectraOS menu"` button).
- **Rule:** "Use sentence capitalization in all places ... only capitalize
  specific names" (HIG `index.xml:915-925`).
- **Code:** `Deskbar.swift:345,350`.

---

## 9. Functional bugs found on the way

### FB1. `time` prints how the system is built
- **Seen:** photo 1438 and 1439; `rc-time.png`: `time: no UTC page to write
  (its manifest's `clock`)`.
- **Cause:** rio mounts `/bin` from bootfs (`shell/rio/rio.manifest`), which
  holds the *time service's* program, named `time`
  (`services/time/Main.swift:49-52`); rc runs it as though it were a
  command, and it refuses because it was not started with the UTC page.
  There is no `time` command.
- **Rule:** HIG `index.xml:179-190`, `:849-875`; the command line's own
  rules (`:955-1026`).
- **Fix:** rename the service's program, and keep services out of rc's
  `/bin`.

### FB2. rc's `/bin` is every program in the image
- **Seen:** `rc-time.png` (`ls /bin`: `virtio-blk`, `virtio-gpu`, `xhci`,
  `scmi`, `sky1-reset`, `trace-test`, `spawn-test`, `warmboot-test`, `wedge`,
  ... beside `ls`, `cat`, `rm`).
- **Cause:** `rio.manifest` mounts all of `bootfs/bin`.
- **Fix:** a user commands directory apart from drivers, services and tests.

### FB3. rc can't open a folder in Tracker
- **Seen:** `rc-time.png`: `echo /data >/mnt/plumb/folder` gives `echo: write
  error: permission denied`. The plumber's folder port is the way
  Tracker opens folders (`man/4/tracker`); either rio's namespace lacks
  the right or the port is not for it. Not traced.

### FB4. rio died at its first start in the capture
- **Seen:** the log of every run: `crashd: rio ... general at 0x...`,
  `launcher: rio exited -1028, restarted`; the rc window comes up on the
  restart. The photos show no such notice, and the capture's image mixes
  this tree's kernel with another build's programs (see `capture/run.sh`),
  so this is **unconfirmed** and not counted as a defect.

### FB5. Zoom hides what is under Deskbar
- WF5, counted there.

---

## 10. Scales, and the board's resolution

Added 2026-11-29 (the first audit could not look at either).

**Closed (2026-11-29, D203):** SC1 to SC4 are built: each output has a UI scale (100% to 300%, 150% by default at
1920 by 1080), Radharc draws its chrome at it, a window is told it by a `scaling` event (RadharcIPC 14), the SDK and
Kit draw at it, windows open in the middle of their output and cascade, and the prompt follows the output's scale.
What is below is the audit's finding before the change; the pictures are
`1920x1080/scale-*-100.png` and `scale-*-150.png`, taken with `capture/tour-scale.sh`.

**What supports a scale today.**

- *UICore.* `Painter.scale` maps logical pixels to device pixels. Shapes,
  glyphs, icons, hairlines (`hairline`: one logical pixel snapped to whole
  device pixels, as D24 says), clips and the pointer all go through it, and
  `Theme.cqw` (a hundredth of a 1280-pixel logical screen: 12.8 logical
  pixels) is in logical pixels. The hosted tests render Deskbar,
  Preferences, Inspector, text areas, icons and the board's frame at scale
  2 (`DeskbarTests.boardOnesDeskbar`, `DrawingTests`, `MaterialTests` for
  1.5 and 3).
- *Kit.* `Session` reads a window's configure as logical size and pixel
  size and sets the painter's scale to their ratio
  (`ui/kit/platform/Run.swift`, `.configure`), and divides the pointer by
  it.
- *The themes.* Every length is logical (`cqw`, `padding=...`), nothing is
  in device pixels.
- *The trusted prompt.* `PromptLayout.scale(screenWidth:)`: 1 to 3, one for
  each 1920 pixels of the screen's width (one at 1080p, two from 2880).
  It scales with the screen, not an output's scale.

**What doesn't.**

- *The protocol.* `RadharcIPC.Configure` is `seq, width, height, focused`:
  no scale, no pixel size. The SDK's `configure(_:)` (`sdk/native/Window.swift`)
  makes `pixelWidth = width` and `scale = 120` (1x) whatever Radharc says,
  so a Kit window never sees a ratio other than 1. A window's size at
  `open`, its place and its entry in `windows` are in the screen's pixels.
- *The scene.* Everything in `Scene.swift` is device pixels: `tabHeight` 24,
  `border` 5, `snap` 12, `gripLength` 22, `box` 10, `titleInset`, the
  cascade (`60 + 32 n`), the 16 by 16 cursor, the clock's face
  (`ClockFace`), the scene's own frame and the lock screen. Each window's
  chrome is built for one size (`WindowChrome(theme, contentWidth:...)`).
- *Placement.* Deskbar's corner, its menus' room, the workspaces' tiling
  gaps and the apps' first sizes (`session.open(app, width: 420, ...)`) are
  pixel constants.
- *Outputs.* An output has a mode and no scale; `radharc`'s ctl and its
  command line have no word for one; `man/4/radharc` says "every output is
  at scale 1".

**Size of the work.** Not small: *L*, about a week for one engineer who knows
Radharc, and the scene's tests (which assert pixels) move with it, so it was
not built here. The pieces, in order: (1) an output's scale (a setting in
Radharc's ctl and the layout file, per output, 100% to 300% in whole
percents, with a default from the mode and the EDID's size), (2) `Configure`
carries the window's size in logical points, its buffer's in pixels and the
scale; the SDK passes them through, and `open` and `place` take logical
sizes, (3) the scene's constants and the window chrome become logical and
are multiplied where they are drawn and hit-tested, (4) the cursor, the
clock's face, the lock screen and the prompt take the output's scale, (5) a
window that crosses outputs of two scales is configured again at each one.
Kit and UICore need nothing but the SDK's pass-through. The two parts that
can be done alone, first, are (2) with a scale of 1 (no change on screen)
and the app-side defaults in SC3.

### SC1. Radharc has no per-output scale

- **Severity:** wrong. **Fix:** L.
- **Rule:** D24: "one UI scale per output, 100% to 300%".
- **Seen:** not showable; the code is above.
- **Fix:** the five pieces above.

### SC2. At the board's 1920x1080 the UI is two thirds of the storyboard's

- **Severity:** wrong. **Fix:** S once SC1 is there (a default of 150% for
  a 1080p-class mode); not before.
- **Seen:** `1920x1080/deskbar-menu.png`, `guide-inspector.png`. Deskbar
  is 190 px, a tenth of the screen's width (a seventh at 1280); body text
  is 12 to 13 px; the close and zoom boxes are 10 px and the tab 24 px. The
  storyboard's CSS is drawn at 1920 wide with the UI's logical pixel
  1280-based, so at 1920x1080 and 100% the sizes are 2/3 of the
  storyboard's.
- **Rule:** the references are drawn to be read at the storyboard's size;
  HIG sizes follow the font (`index.xml:397-418`).

### SC3. Windows start at fixed sizes and places, in the top left of a large screen

- **Severity:** polish. **Fix:** M.
- **Seen:** `1920x1080/find-appearance.png`: Guide, Inspector, Find and
  Appearance open at the same few hundred pixels from the top left (cascade
  steps of 32 px), the terminal at 650x430 and the log at 800x490: the right
  half and the bottom half of the screen are empty. The preference windows
  are 420 px wide.
- **Code:** `Scene.swift` (`60 + 32 * n`, the first place of a window),
  each app's `session.open(... width:height:)`.
- **Fix:** sizes in the font's units (cells for rc, columns for Guide), the
  first place a fraction of the output's free area.

### SC4. The prompt steps its scale by width

- **Severity:** polish. **Fix:** S.
- **Seen:** `1920x1080/prompt.png`: 448 px wide, a quarter of the screen
  (fine). `PromptLayout.scale` is `(width + 960) / 1920`, so a 2559-pixel
  screen has 1x and a 2560 one 2x: the dialog doubles for a third more
  pixels. It follows the screen, not an output's scale (DL1's rule).
- **Fix:** take the output's scale when SC1 has one.

Seen again at this size, and already open: the cascaded menu's chrome
between a submenu and its parent (`preferences-submenu.png`).

At 1920x1080 nothing else was found: the panel's rows, the menu with each
app's icon, the gauges, the workspace buttons, the group boxes of
Appearance and the Guide's page fit and read as they do at 1280x800. The
pictures are in `docs/design/hig-audit/1920x1080/`, taken with
`capture/run.sh` and `capture/tour-1080.sh`.

## Counts

Defects (the functional section is apart):

| Component | Broken | Wrong | Polish | Total |
|---|---:|---:|---:|---:|
| Window frame and tab (WF) | 2 | 4 | 2 | 8 |
| Deskbar (DB) | 2 | 4 | 1 | 7 |
| Menus and menu bars (MN) | 1 | 3 | 1 | 5 |
| Tracker (TR) | 0 | 1 | 1 | 2 |
| Kit controls (KC) | 4 | 3 | 0 | 7 |
| rc and rio (RC) | 1 | 1 | 1 | 3 |
| Dialogs and the trusted prompt (DL) | 0 | 2 | 1 | 3 |
| Text and language (TL) | 0 | 3 | 1 | 4 |
| Scales and the board's mode (SC, section 10) | 0 | 2 | 2 | 4 |
| **Total** | **10** | **23** | **10** | **43** |

Functional bugs: FB1 to FB3 (FB4 unconfirmed, FB5 is WF5).

## The ten that matter most

1. WF1 (the one-pixel frame).
2. MN1 (the menu bar's titles run together).
3. MN2 with MN3 (menu rows are boxes, groups aren't separated).
4. DB1 (the panel's content against its border).
5. DB4 (the menu over the panel).
6. WF2 with WF3 (no resize marks, no allowance).
7. KC1 and KC2 (cells without padding, a scrollbar over the data).
8. RC1 (the cut first line).
9. DB5 (test programs in the menu).
10. FB1 (`time`'s message).

Six defects (MN1, MN2, MN3, DB1, DB2 and KC1) are one omission:
Platinum Indigo doesn't define the parts that Deskbar, the menus, the menu
bars and the tables ask for, so they inherit boxes from `menu`, `menubar`,
`deskbar` and `table` (`Resolve.swift:255-276`). A theme change of perhaps
fifty lines in `platinum-indigo` (and a test that every part the code
names is defined, or deliberately inherited) fixes them at once. From the
code the missing parts are: `menu.row`, `menu.row.hot`, `menubar.title`,
`menubar.title.open`, `menubar.rule`, `table.cell`, `table.rule`,
`table.rule.row`, `deskbar.menu`, `deskbar.menu.text`, `deskbar.rule`,
`deskbar.tray`, `deskbar.clock`, `deskbar.app`, `deskbar.app.text`,
`deskbar.app.on`, `deskbar.app.count`, `gauge`, `gauge.bar`,
`gauge.value` and `window.tab.widget`.

## What could not be checked

- **200% and other scales.** Radharc draws every output at scale 1
  (`man/4/radharc`, the display driver's outputs), so no run could show
  a scale above 100%. Section 10 says what supports a scale and what
  doesn't. Kit's apps were drawn at scale 2 by the hosted tests (Deskbar,
  Preferences and Inspector are rendered at 2 there) and look right; no
  QEMU run has one.
- **The board's own screen.** The 1280x800 QEMU capture matches the photos
  closely (the same panel, menu, gauges, cut line, `time` message). The
  board's mode was run in QEMU at 1920x1080 (section 10); its own
  1680x1050 and its Mali composer were not.
- **The photos' app list** came from the board's image (the `app`
  manifests in `kernel/CMakeLists.txt`'s board desktop); the QEMU image
  shows only Inspector, Guide and the preference apps.
- **Keyboard mnemonics and menu triggers**, tab focus order and the
  accessibility theme were not exercised.
- **Cursors** other than the arrow: Radharc has one shape; no region was
  tested for a different cursor.
- **Replicants and Deskbar's tray**: Deskbar here has no tray icons to judge.
- **The Be Book's Deskbar and Tracker chapters** are not part of the
  Be Book's Interface Kit pages; Haiku's source stands in for them.
- **rio's first crash** (FB4).
- **Dragging a Tracker icon, a Tracker icon view, the lock screen and the
  notices drawer** were not captured.
