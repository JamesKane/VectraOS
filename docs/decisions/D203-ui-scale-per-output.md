# D203. Each output has a UI scale from 100% to 300%: Radharc draws its chrome at it, a window learns it from a `scaling` event before its configure (RadharcIPC 14), the SDK and Kit draw at it, a window opens in the middle of its output and cascades, and the trusted prompt follows it (2026-11-29, closes the HIG audit's SC1 to SC4; carries out D24's scale and D120's per-output scale)

D24 said "one UI scale per output, 100% to 300%; bevels and outlines are one
logical pixel snapped to whole device pixels", and D120 gave each output "a scale
in 120ths". Neither was built: Radharc drew its chrome in device pixels, the SDK
made every configure `pixelWidth = width` at `scale = 120`, a window opened at a
corner by fixed pixels, and the prompt stepped its size by the screen's width.
At the board's 1920 by 1080 the interface was two thirds of the storyboard's
size (`docs/design/hig-audit.md`, section 10).

## The decision

- **The unit.** A scale is n/120 of a device pixel to a logical pixel, from 120
  (100%) to 360 (300%): the SDK's own (`Configure.scale`), so that Radharc and a
  client's painter agree on the factor to the last digit. Percents in 25% steps
  are whole 120ths (125% is 150, 150% is 180); any other whole percent is
  rounded to the nearest. `UIScale` (`services/radharc/lib/UIScale.swift`) is
  that arithmetic, hosted and tested; the SDK and Kit use it too.
- **Each output has one,** set in this order: its own (`ctl`'s `scale ID
  PERCENT`, kept as `Outputs:<id>:Scale`), else the one for every output
  (`Appearance:Scale` in Settings, the Preferences control "Size of the
  interface"; `ctl`'s `scale PERCENT` writes it), else the automatic one.
- **The automatic scale (SC2).** The screen is taken to be 1280 by 720
  logical pixels at most, which is what the themes' `cqw` (a hundredth of 1280)
  and the storyboard's proportions assume: the smaller of width over 1280 and
  height over 720, to the nearest 25%, within 100% and 300%. A 1280 by 800 or
  1366 by 768 screen is 100%, 1600 by 900 is 125%, **1920 by 1080 is 150%** (the
  storyboard's size: Deskbar is `15cqw`, 288 pixels, a seventh of the width
  at 1920, a tenth before), 2560 by 1440 is 200%, 4K is 300%. Where the EDID
  gives the width in millimetres (byte 21, in centimetres), the density's scale (96
  dpi is 100%) takes over if it is larger, so a small dense screen (a 13 inch 4K)
  is not left tiny; density never lowers it, so that a 24 inch 1080p monitor, 92 dpi,
  is still 150%. An output with no EDID size (QEMU's, or a driver that has none)
  has the pixel rule alone.
- **A window has the scale of the output that holds most of it.** The scene keeps the
  outputs (`Scene.outputs`) and each window's scale (`SceneWindow.scale`); the
  service settles them before each frame (`settleScales`). A window moved to an
  output of another scale keeps its logical size (its content is that many
  device pixels at the new scale) and is configured again; a popup and a view
  take their owner's or host's. Its frame is drawn again at the new scale by the
  frame drawer's thread, as it is for a new title.
- **What Radharc draws at the scale.** The theme's `window.*` parts are logical
  lengths (D199): the frame template and its nine slices, the border, the tab, the
  boxes, the grip, the shadow and the glow are drawn by UICore's painter at the
  scale, snapped to whole device pixels (`hairline`: a logical pixel is one
  whole device pixel at 100%, two at 150%, three at 250%, never a blurred
  one and a half); the hit tests (border, grip, boxes) use the frame's own
  pixels; the clock's face is drawn at it; the scene's own plain frame (where
  a window has none of the theme's yet) takes `Scene.border`, `tabHeight`,
  `box`, `gripLength`, `snap` and the least size as logical lengths times the
  scale; the cursor is the base shape's pixels repeated to 16 logical pixels
  (the sheet in the GPU's texture is 48 pixels a cell, sampled at the size in
  force); the lock screen and the trusted prompt (below) are at the scale of
  the output they are on. The kept frame of an app (`Frames`) stores its size
  in logical pixels.
- **The protocol, version 14.** `Configure` stays as it was: its `width` and
  `height` are the buffer's size in device pixels, so a client built for 13 reads
  it as before and draws at 1x. A client that wants the scale calls
  `Window.acceptScaling()` (since 14), and from then on each `configure` is
  preceded by `Window.scaling(Scaling)` (since 14: the configure's `seq`, its size
  in logical pixels, the scale in 120ths), and one comes at once for the
  configure in force. This is in place of a field in `Configure`: a struct's
  fields are exact in the wire format (a reader fails on bytes left over), and a
  connection carries no version, so a longer `Configure` would break every
  client built for 13 and an event it didn't know would too; a client asks, and
  only then is sent what it can read. An older Radharc refuses the call and the
  SDK's window is what it was.
- **Sizes.** A client asks for sizes in logical pixels (`Compositor.open`, `Window.setLimits`)
  and Radharc makes them `UIScale.device` of them, so that a window opened
  420 by 300 is 630 by 450 at 150%. A resize by the pointer gives whole logical
  sizes (`UIScale.fit`), so that what a client draws at the scale fills its
  buffer to the last pixel: the buffer's pixels are the painter's snap of the
  logical size (UICore rounds the same way), and the size told back is the one
  asked, always (`UIScale.logical`). Sizes that come from the screen (the
  desktop, a fullscreen window, a tiled one) are told as the fewest logical pixels
  that reach their pixels. A view's size is in device pixels until embedded: the
  embedding gives it its area. Everything else that places or sizes in a window
  is in the window's device pixels at the protocol (`place`, `Windows.move` and
  `resize`, the popups' and embeddings' and the clock's areas, `present`'s
  layers), and the SDK takes the logical points a program uses and gives them
  as device pixels at the window's scale, so that Kit's popups, embedded views
  and Deskbar's clock stay where their text is.
- **Where a window opens (SC3).** `Scene.open` takes the output the pointer is
  on, the part of it a panel leaves, and puts the first window in the middle of
  that, the next each a tab's height and a border down and to the right, eight
  steps at most (fewer where the area has no room for them), then back to the
  first: Be's cascade, by the screen and the scale, not by pixels from a
  corner. A window that places itself (`place`: Deskbar's corner, Tracker's
  folders) goes where it says; one that has an app's kept place opens there.
  Radharc zooms to the part of its own output a panel leaves.
- **The trusted prompt (SC4).** Its face is a bitmap, so its pixels are a whole
  number of device pixels: the UI scale of the output it is on, to the nearest
  whole number, halves down (`PromptLayout.scale(ui:)`: 1 up to 150%, 2 up
  to 250%, 3 past it), in place of `(width + 960) / 1920`. A 2559 and a 2560 wide
  screen at 100% are the same. It is on the output the pointer was on when it was
  asked, and so are the lock screen and the chooser's view.
- **Settings and `ctl`.** `Appearance:Scale` is `automatic` or one of 100, 125,
  150, 175, 200, 250, 300 (Preferences, Appearance); `ctl` takes `scale auto`,
  `scale 150` and `scale 1 200` (output 1 only), any whole percent from 100
  to 300; `status` has a `scale` line, and an `output` line for each output with
  its place and scale and whether it was set or automatic.
- **Deskbar** lays itself out in logical pixels, and converts what the window list and the screen
  give (device pixels) for its menus' room, its menu's place for its test and the
  panel's own size.

## What it replaces

D199's prompt scale by the screen's width; the scene's device-pixel `40 + 32 n`
cascade; the SDK's `pixelWidth = width, scale = 120`.

## Not done

- A window that spans two outputs is at one scale: the other shows it as it is
  drawn (D120's "resampled" is not done: it is drawn at the scale of the larger
  part, and composed as pixels).
- Rio's wctl rectangles are screen pixels; a window it opens is that many
  logical pixels, so at more than 100% it is that much larger than its rectangle
  says.
- The scene's own frame and the lock's and the prompt's bitmap text are the 8 by 16 face at a whole
  number of pixels, not outlines at the scale.
- Fractional scales between 25% steps are accepted in `ctl` and Settings' file,
  and are not offered by Preferences.
- The audit's sizes in the font's units for apps' first sizes (a terminal in
  cells, Guide in columns) are the apps' own logical sizes, as before.
