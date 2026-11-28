# D184. A window presents FIFO or mailbox: a window-level mode in Radharc's protocol, where a drawn present replaces those queued before it, their images free at once, and a vblank shows the newest drawn; the Vulkan layer offers MAILBOX on a Radharc surface over it, and IMMEDIATE stays out (2026-11-28, the owner asked for MAILBOX)

vkmark in a window of Radharc's scored 58, held to the display's 60 Hz,
against 2088 in GNOME and 2539 in sway, which both present mailbox
(`docs/boards/orangepi-6-plus/vk.md`, "The reference"). The two weren't
alike: Radharc took one present of a window a vblank and a window waited
for its credit, so the Vulkan layer offered FIFO only. The owner asked
for MAILBOX in Radharc and in the layer's swapchain, so that the windowed
comparison is like for like (D177).

## The decision

- **A mode of the window, not a mark on a present.** `Window` gains
  `setPresentMode(mode)` (since 12), `fifo` at first or `mailbox`, from
  the next present on. `present` stays the one present call and keeps its
  parameters, credits, acquire and release counters and `frame`. A mark on
  each present would change `present`'s parameters, breaking every client,
  or add a second present call, a second path for one job (principle 1).
  A mode is also what Vulkan has: a swapchain's present mode is fixed when
  it is made, and a window has one swapchain at a time.
- **What mailbox does.** At a present, and at each latch, every queued
  present before the newest drawn one is *replaced*: it is never shown,
  gets no `frame`, and the release counter of each image it read that
  nothing shown or queued still reads is raised at once, to the number of
  the last present that read it (as a latch raises it). The latch takes
  the newest drawn present. So a present that is drawn when it arrives
  replaces the queued one before the call returns, and the client has
  that image back without waiting for a vblank; a present not yet drawn
  leaves the drawn one before it queued, to be shown if the vblank comes
  first, and replaces it once drawn.
- **Latching takes only drawn presents**, as before; mailbox changes
  which. Vulkan's MAILBOX keeps a single-entry queue whose new request
  replaces the old one as it arrives; what the user sees there is, at each
  vblank, the newest request whose wait semaphores have signalled, or the
  image already shown. Replacing on arrival here would leave nothing to
  show while a client's GPU runs a frame behind it: its newest present is
  always the one the GPU is still drawing, so a latch would find it not
  drawn at every vblank, and the screen would never change. Replacing only
  by a drawn present shows the newest drawn frame at each vblank, which is
  what MAILBOX shows, and never tears. The cost is that the image of a
  drawn present a newer one has not yet replaced is held until it does:
  a swapchain needs one image more than FIFO's (below).
- **Credits.** A mailbox window may have 3 presents queued, its latency
  aside; one more is refused (`noCredit`) only when none of the 3 is
  drawn. A client that keeps one present not yet drawn at Radharc never
  sees it. A `frame`'s credits are those left.
- **Status.** `/svc/windows/status` has `mailbox windows <n> replaced
  <n>`, the windows presenting mailbox and the presents replaced since
  Radharc started, and a line for each such window, `mailbox <id>
  presents <n> replaced <n>`.
- **Direct scan-out is unchanged.** A replaced present was never composed;
  the latch composes the present it takes into the targets the display
  shows, as before, and a window's image is read only while a present
  shown or queued names it.
- **The Vulkan layer.** `vkGetPhysicalDeviceSurfacePresentModesKHR` gives
  FIFO and MAILBOX on a Radharc surface, and a MAILBOX swapchain sets its
  window's mode. A present never waits for a frame; before it presents,
  the CPU waits for the GPU to finish the swapchain's last present, so at
  most one present not yet drawn is at Radharc and that one replaces the
  one before it when the next arrives. A MAILBOX swapchain on a window has
  four images, whatever `minImageCount` asks (`maxImageCount` is 4): one on
  the screen, one drawn waiting, one being drawn, and one free to acquire.
  An acquired image's semaphore and fence carry the GPU work of its last
  present, as a headless swapchain's do, in case it was given back before
  that work was done.
- **The SDK** has `Loop.setPresentMode(_:_:)`; `canPresent` is true for a
  mailbox window, and a restarted compositor is told the mode again. Kit,
  GLES's EGL windows and Loinnir's presentation keep FIFO.
- **IMMEDIATE is out.** Radharc composes the whole desk at its vblank into
  images the display shows from the next one; nothing reaches the screen
  between two vblanks, so there is nothing for IMMEDIATE to do that
  mailbox doesn't, and tearing would need a scan-out that changes during
  a frame, which neither the boot framebuffer nor the display class has.
  FIFO_RELAXED is out for the same reason.

## As built (2026-11-28)

- **The display's present is made outside the state's lock.** The first
  board run scored 2977: each window present waited 0.1 to 1.7 ms for
  Radharc's lock, which the latch held while linlon's `present` returned
  at the display's latch. Radharc's vblank is its own (60.0 Hz against
  the display's 59.9), so that wait grew by about 13 us a frame to a whole
  frame and began again (vk.md, Known problems). Where the GPU's frames
  are shown as they are, the latch thread now draws under the lock and
  gives the target to the display after dropping it; the display sink has
  a lock of its own for its channel (state, then sink). The score went to
  6051. FIFO is unchanged by it: its presents wait for a frame anyway.

## What it replaces

FIFO as a window's one mode (radharc(4), the Vulkan layer's "FIFO is the
one present mode") and vkmark's port turning mailbox into FIFO (its patch
0003). Nothing else presents; there is still one present path.

## Consequences

- RadharcIPC is version 12; older clients are unchanged and present FIFO.
- vkmark's windowed run presents mailbox, its default, and its numbers
  compare with GNOME's and sway's (vk.md); `-p fifo` gives FIFO's.
- A mailbox client draws as fast as its GPU goes, each present an IPC call
  to Radharc: a window with nothing to wait for costs Radharc a call a
  frame, as a Wayland compositor's commit does.
- Open: EGL's swap interval 0 (D183's open item) could be mailbox, not
  done here.
