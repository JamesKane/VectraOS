# D193. UIGPU draws UICore's display list on the GPU: one draw of one shader from the quads' own bytes and their clips, the glyph and image atlases mirrored in textures, Kit's windows drawn into their own sRGB frames, the CPU renderer the reference and the fallback, and the GPU stack linked by the programs that ask (2026-11-28, V6g item 9; for the owner's review; completes D121's part 8, uses D174's window presentation and D184's mailbox)

Kit applications draw UICore's display list on the CPU, through D129's span
kernels, into their window's buffer. D121 left the GPU's side as part 8,
"UIGPU (`ui/gpu`): UICore's display list drawn by Loinnir, for apps", and
listed it under "Not yet" with buffer objects and the copy through the CPU.
Since then D174 gave Loinnir windows whose frames are the window's own
images (no copy, on the Mali driver; the GPU's copy into the window's
memory under Venus), so what D121 could not do, a frame that reaches the
window with no pixel copied by the CPU, is there.

## Decided

- **One shader, one draw, the quads' own bytes.** `UIQuad` was made to be
  the GPU's layout ("64 bytes, the GPU shader's layout", pinned by a test),
  so the lowering writes its fields as they are, and the fragment shader is
  the CPU renderer's code (`Render.swift`) as GLSL: a shape's signed
  distance in `rounded`, `cutBox` and the rest, coverage `1/2 - d`, the
  border band mixed in light, the glow under the whole shape; a material's
  gradient, bevel, stripes, checks and dots; a glyph's coverage or
  distance field (the median of three, the bilinear filtering done by hand
  from `texelFetch` and clamped to the glyph's rectangle as the CPU's); an
  image's alpha. The vertex shader gives each instance the pixel box the
  CPU's loop for its kind visits, so the pixels drawn are the same ones.
  Alpha and coverage are rounded to the 255 steps the CPU blends at. A frame
  is one draw: Radharc's compose shader does the same with one instanced
  quad draw (D121), and a pass of more than sixteen draws is refused on
  Mali (loinnir(2)).
- **A clip is part of the instance, not a scissor.** The Mali driver takes
  one scissor a pass (the whole target) and the display list has a clip
  for each scrolled or clipped box. The lowering finds each quad's clip as
  the CPU renderer does (rounded, within the target, replaced at the same
  quad) and writes it after the quad, 80 bytes an instance, and the vertex
  shader's pixel box is within it. A quad that is clipped away is not
  written.
- **Glyphs and images come from the painter's own atlases.** A
  `GlyphCache` and an `ImageCache` already are the atlases the CPU draws
  from (D107; text(2)): the coverage atlas, the distance fields' and the
  colour atlas. UIGPU mirrors each in a texture (`r8`, `rgba8`, `rgba8`),
  made when a quad of its kind is first drawn and uploaded whole when its
  `generation` or `count` changed, through a staging allocation not
  written again until the copy it last made is done. Nothing is sent per
  glyph, no second atlas or glyph format exists (principle 1), and the
  fontgen atlases and MSDF are what the CPU draws too. An upload per
  changed atlas is a cost (a new glyph copies 1 MiB, a new field 4 MiB);
  the `Atlas`'s dirty rectangle (`takeDirty`) would send less, but needs
  a sub-rectangle copy Loinnir's `copy` doesn't have, and a failed frame
  would lose a rectangle that `generation` and `count` can't. It is left
  in uigpu(2)'s BUGS.
- **Text's contrast direction is found at the lowering.** Light's
  `overText` raises coverage for ink darker than the pixel beneath and
  lowers it for lighter ink, comparing luminances at each pixel, which a
  blender can't read. The lowering finds the ground instead: the fill of
  the latest opaque shape before the glyph that holds the glyph's centre
  (64 quads back at most), else the window's colour, and the shader
  compares the ink's luminance with it. It is the CPU's answer wherever a
  glyph lies over one flat opaque ground, which is nearly all of Kit's
  text; over a gradient, a picture or a translucent shape it may be the
  other direction (uigpu(2), BUGS). One mechanism: the other choices were a
  second pass reading the target (a barrier and a copy for each text run)
  and framebuffer fetch, which Loinnir has no way to name.
- **The target is sRGB.** The CPU blends in linear light (D110); a
  `bgra8srgb` target does the same in the blender. `Loinnir.open(window:
  loop:format:)` takes `.bgra8` (as before) or `.bgra8srgb` for the ring of
  frames, whose bytes are the window's sRGB pixels either way. A small
  addition to Loinnir's present, not to the core's submission path.
- **The window is drawn whole, each time.** The CPU path draws the region
  that changed into the buffer that was behind (`age`); the GPU path has
  no such buffers, and a draw of the whole frame costs less than the
  history (the frame is one draw of a few thousand instances). After a GPU
  frame, the CPU's buffers are out of date, so the next CPU frame draws all
  of itself.
- **The CPU renderer is the reference and the fallback.** `draw` throws for
  what the GPU can't do: a texture it can't make, a submit it refuses, a
  frame of more quads than `maxInstances` (262144; also how the test makes
  a frame the GPU refuses). Kit then draws the frame on the CPU; a window
  whose GPU fails three frames running draws on the CPU from then on, and a
  popup always does. A window with no GPU (no `mount /dev`, no device)
  never has one.
- **Kit asks, in a library of its own.** `Session.drawOnGPU()`, in KitGPU,
  gives each window opened after it a Loinnir and a renderer; `KitPlatform`
  has only the protocol it calls (`WindowGPU`). If KitPlatform imported
  UIGPU, every Kit program's dynamic link would need the Mali and Venus
  stack (D124: bound at start) whether it draws on the GPU or not. This
  way a program that doesn't ask doesn't link it, and the question is a
  line of its `main`. Which Kit programs ask is the desktop's to decide as
  the board proves them; today kit-gpu-test asks, and kit-test asks to
  check what a program finds with no GPU.
- **Held to the CPU's frame within 3 steps.** The same bound
  compose-test holds Radharc's GPU frames to on Mali (D174 section 6): a
  channel within 3 of the CPU's at every pixel of the kit frame in each
  shipped theme at 100% and 200%, which draws every control, border,
  bevel, glow, gradient, glyph size and arrow the themes have. Under
  Venus the host GPU rounds as it likes: reported, and a frame with more
  than one pixel in fifty beyond 3 steps fails. It is a tolerance, not
  bit-exactness: single precision where the CPU's distance is double, the
  hardware's linear blend where Light's is a table, and the ground
  approximation above. The kit frame's CPU digests (D107) stay the CPU's.

## Where it departs from D121

- D121 put UIGPU after Radharc's GPU renderer and says "UICore's display
  list drawn by Loinnir, for apps": followed. D121's Radharc renderer
  copies the frame through the CPU into its shadow; UIGPU's frames reach
  the window with no CPU copy (D174's present), which D121 listed as not
  yet.
- D121 names the module `ui/gpu`; it is two, `UIGPULowering` (UICore only,
  tested on the host, since Loinnir's hosted build needs the Linux host
  Vulkan) and `UIGPU`, and a third library, KitGPU.

## The budget

`theme.compose.4k` (6-7 ms against 1.5, D121's built note and the
roadmap's "Carried forward") is Radharc's: a 4K scene of twelve windows
composed, submit to done, with its copy into host-visible memory in it.
UIGPU does not change that compose, and no budget of this decision
claims it does. What it changes is the windows Radharc composes: a window
a Kit program draws on the CPU is a buffer Radharc uploads into a texture
each time its window presents (the `staging` copy before every pass, which
took a 1080p frame from 0.6 ms to 17.5 ms with another GPU context beside
it, the roadmap's item 9), and a window UIGPU draws is the GPU's own image,
which Radharc's renderer samples where it lies where the device imports it
(Mali's) and uploads where it can't (Venus). Item 9's other half, the 17 ms
copy beside another GPU context, is the core's and mali(3)'s. The numbers
this change measured on the Orange Pi 6 Plus (compose-test, 2026-11-28, the
Mali driver) are:

| Kit frame (432 by 466 logical pixels) | GPU, submit to done | CPU renderer | Most a channel differs |
|---|---|---|---|
| Platinum Indigo, 100% | 0.68 ms | 1.23 ms | 2 steps |
| Platinum Indigo, 200% | 1.42 ms | 3.34 ms | 3 steps |
| Neon Tab, 100% | 0.48 ms | 1.57 ms | 2 steps |
| Neon Tab, 200% | 1.19 ms | 5.24 ms | 2 steps |

No pixel of the four is more than 3 steps from the CPU's (7, 41, 10 and 3
pixels are more than 1). The GPU's time is the whole frame, atlas upload
and the wait for the GPU included, and its first frame in each theme made
the atlases. `theme.compose.4k` on the same runs was 1.474 ms
(Platinum Indigo) and 1.494 ms (Neon Tab), the targets shown as they are:
under its 1.5 ms, but not by UIGPU, which composes nothing; the 6-7 ms of
the roadmap's old note was under Venus and before the native driver's
direct targets. A run before this change, of the same Radharc, was not
made: nothing in the compose's path changed. UIGPU has no budget of its
own, since it makes no promise the bench can hold it to yet: a Kit
desktop's frame time on the board (V6g's exit) is where it would.

## Not covered

- Damage regions on the GPU, a sub-rectangle upload of an atlas, a
  popup on the GPU, and a gradient or picture ground for text's contrast.
- Programs of the desktop (Deskbar, Tracker, rio) asking for the GPU: each
  is a line, and a board run of the desktop with them is the evidence it
  needs.
- Buffer objects and a display that shows a GPU's frame without Radharc's
  composition: D121's other "not yet".
