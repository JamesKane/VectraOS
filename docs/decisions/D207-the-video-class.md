# D207. The video class: sessions as clonable directories, bulk on one ring pair for each port, frames as VMOs handed over by ownership with a timeline fence, the engine's firmware session behind it, and no V4L2 (accepted by the owner, 2026-12-03; extends D6, D43, D58, D82, D120; keeps D4)

Status: accepted (the owner, 2026-12-03). Nothing of the class is built: this slice
(`drivers/video/vpu`, vpu(3)) brings the Sky1's engine up and boots its
firmware to the first answers, and the class is what a host would serve
above that. The owner ruled on points 4 and 7 and on memory accounts as written below.

The Sky1's video engine (CIXH3010, an Arm China Linlon of the Mali-V
family: four cores, four hardware session slots, per-codec firmware)
decodes H.264, HEVC, VP8, VP9, AV1 and more, and encodes H.264, HEVC,
VP8, VP9 and JPEG (chinese-wall `linlon-vpu` 00). V6f's item 7 needs
H.264, HEVC and VP9 decode and H.264 and HEVC encode, and V14's player
needs the decoded frames to reach the GPU and the display with no CPU
pixel copy. Principle 8 says what moves: a buffer is a VMO, a format
descriptor and a timeline fence. D82 says how a class is shaped: a
device directory for control, the one ring for bulk. No Plan 9 or 9front
directory exists for a codec, so the shape below is ours, built from
D82's two parts.

## What the engine's firmware offers

The firmware's session model (03) is already stateful and asynchronous,
and a class that keeps its shape costs no translation layer:

| Engine | The class |
|---|---|
| A session: one codec, one direction, its own firmware copy and page table (02), attached to one of four LSIDs while it runs and time-multiplexed when there are more (03 section 3.7) | A session, opened by `clone`. The host runs the multiplexing; a client sees as many sessions as memory allows, each with its own budget |
| Message queue: `GO`, `STOP`, `SET_OPTION`, flushes, `JOB`, `SWITCH`, `PING` and the firmware's replies and events | The session's `ctl` and its event lines; `JOB`, `SWITCH`, `PING` and the idle handshake are the host's alone |
| Input queue: bitstream buffers (decode), frames and parameters (encode) | The `in` port's ring pair |
| Output queue: frame buffers (decode), bitstream buffers (encode) | The `out` port's ring pair |
| `FRAME_ALLOC_PARAM` and `SEQUENCE_PARAMETERS`, then the decoder stops until `OUTPUT_FLUSH` | The `sequence` event, with the allocation hints; the client answers with a new frame pool, or `reuse`, and the host flushes |
| The firmware's own memory requests in two regions (RPC) | The host's, charged to the session's own account, which is its client's |

## The decision

1. **A class `video`, one directory for a device**, in the driver host's
   tree and bound by devmgr at `/dev/video/N/`:

   | File | What |
   |---|---|
   | `caps` | Read only text: the codecs and directions (`h264 dec`, `hevc enc`, ...), each with its profiles, levels, largest picture, the frame formats it outputs or takes (`nv12`, `p010`, `afbc-nv12` ...), the cores usable and the sessions open |
   | `status` | Read only text: the engine's state, as the driver's status |
   | `clone` | Reading it opens a session (Plan 9's ether `clone`) and gives its number |
   | `S/ctl` | A session's control lines, below |
   | `S/status` | The session's counters, its core and LSID, the firmware's version |
   | `S/in`, `S/out` | The ports: where a client attaches a ring pair and a pool (Node's `attach`, D67) |

   `ctl` takes lines: `codec h264 dec`, `format nv12`, `size 1920 1080`,
   `option <name> <value>` (the firmware's options by name: `nal-format`,
   `frame-reorder`, `rate-control`, `gop`, `qp`, ...), `start`, `stop`,
   `flush in`, `flush out`, `reuse`, `close`. A read of `ctl` blocks for
   the next event line (D84): `sequence <w> <h> <format> <buffers>`,
   `eos`, `error <code> <text>`, `source-changed`. rc and cpu can drive
   a session and read what it says; a typed IDL is not needed for
   control, which is low rate (principle 6, D82).
2. **Bulk is the one ring, a pair for each port** (architecture §3,
   D43): a submit ring (client to host) and a completion ring (host to
   client), slots in the IPC wire format (D6, principle 7), each
   slot a fixed-size record: the buffer's index in the port's pool, its
   offset and length, the flags (`eos`, `sync`, `config`, `end-of-frame`,
   `corrupt`, `rejected`), the user tag (a timestamp the engine copies from
   input to output), and for a frame the frame descriptor. There is no
   second queue format: the engine's `BITSTREAM` and `FRAME`
   descriptors (03 section 3.5.8 and 3.5.9) are what the host builds
   from a slot, and a completion slot is what it makes of a returned one.
   `PARAM` messages (rate, region of interest, colour description) are
   slots of a `param` kind on the encoder's `in` ring. A port's doorbell
   is the ring's (no syscall while both sides are busy).
3. **A pool is VMOs, a buffer is one VMO handed over by ownership.**
   Attaching a port registers its pool, a list of VMOs; the host pins
   each (`PinnedMemory.pin`: the engine's MMU needs no contiguous
   memory) and maps its pages into the session's table, bitstream
   buffers in region 0 and frames in region 1 (02 section 2.5), once, at
   registration. A submit slot gives the buffer to the engine; the
   completion gives it back; between, the client doesn't touch it. A
   frame's VMO is then passed on whole: no pixel is copied from the
   engine to the GPU or the display.
   - **Who allocates.** The class offers `alloc` on `S/out` and
     `S/in`, which makes the pool's VMOs with the cache policy the engine
     needs (write-combining: the engine isn't coherent, 02 section 2.6,
     and Mali's buffers are the same). A client's own VMO is refused
     unless its policy already is that; the host does no cache
     maintenance behind a client's back.
   - **The format descriptor** is the frame's: format code, planes'
     offsets and strides, the AFBC parameters, the visible and the
     allocated size, the crop; the engine reports these (03 section
     3.5.5, 3.5.8). It travels in the completion slot, so the receiver
     needs nothing else.
   - **The fence** (D58): each session has a timeline, a kernel counter
     the host advances as completions arrive. A completion slot carries
     the value that means the frame's pixels are in memory. A consumer
     waits on the timeline (the GPU's own timeline wait, or the display's
     flip) and the CPU is out of the path.
4. **To the GPU and the display: the same VMO, by hand-over.**
   - To the GPU: the frame's VMO is imported by `importVMO`, as Radharc
     already imports its clients' images (D121), and sampled as a
     texture in the format the descriptor says; where the format is the
     AFBC the engine writes (`afbc-nv12`) and the Mali GPU reads
     (that the Sky1's Mali-G720 samples that AFBC variant is to be checked
     against the engine's own, 03 section 3.5.8), no conversion pass runs.
     NV12 and P010 need YCbCr sampling in the core, which it must
     carry; if it doesn't yet, that is that work's item, not a copy.
   - To the display: `show` of the VMO (D120) where the DPU reads the
     frame's format on a plane; otherwise Radharc composes it through
     the GPU. The decision for each is the format the two sides share,
     chosen at `sequence`, not a conversion step in the class.
   - **The class always offers the engine's own format** (the owner,
     2026-12-03). It never narrows its formats to what the DPU scans
     out; Radharc chooses between direct scan-out and composition
     through the GPU.
5. **Sessions are isolated and bounded.** Each has its own page table,
   its own firmware pages and its own queues (02, 03 section 3.2), so
   one client's frames are not another's. The firmware's own memory
   (decoded picture buffers in region 1, its RPC allocations) is charged
   to the session's own account, charged to its client (the owner,
   2026-12-03), and `clone` fails when the account's
   budget is spent. The firmware can't reach a page that isn't in its
   table, and the table holds only what the session registered: the
   engine is a device with its own MMU (`own-mmu`), whose host the kernel
   trusts with all memory today (`vx hardware trust`); a session's
   containment is the host's, and a hardware IOMMU in front of the engine
   would add a second line if the Sky1 had one (it has none, 00 section
   0.3).
6. **Software decoders are the same class.** V14's software decoders (AV1
   and VP9 first, H.264 on a board with no engine) are sessions of the
   same files served by a process,
   so a player has one path (principle 1). The format descriptor and the
   fence are the contract; nothing in them names the engine.
7. **Not V4L2.** The vendor driver's V4L2 memory-to-memory interface (04)
   is ioctls over file descriptors, `videobuf2` queues, request-based
   buffer ownership and `dmabuf` import and export. We keep from it what
   is a fact of the engine, not of the interface: the stateful decoder's
   sequence-change flow (flush, reallocate, requeue) and the buffer flags.
   We have no ioctl, no `VIDIOC_*` and no `dmabuf`: the port is a ring and
   a pool of VMOs. A port to Linux's V4L2 for a Linux binary, if ever
   wanted, is a tier-1 shim over this class, not a second kernel
   interface.

## What it replaces

Nothing: it is the first video mechanism (principle 1). It rules out a
`VIDIOC_*`-shaped interface beside the ring, a second buffer format
for video (a "dmabuf" beside the VMO), and a copy from the decoder's
output to a texture.

## Budgets

Every one is a running check.

- `video.vpu.boot_ms`: the first doorbell to the firmware's answer to
  its ping, in the driver's status now (limit 2000 ms, the first
  measurement; tighten it when measured).
- `video.copies = 0`: bytes the host copies between a client's buffer
  and the engine. A session counts them (a `config` slot's parameters
  excepted: they are words); `vx test` fails a non-zero count. The check
  is built with the class.
- `video.ring_kicks = 0` in steady state, the same as `ring_kicks`
  (architecture §3).
- `video.decode_1080p60`, `video.encode_1080p30`: sustained frame rates
  on the board for the exit's clips, as the engine's own table allows
  (00 section 0.6: 486,000 macroblocks a second is 1080p60), judged by
  `vx bench` under the board's run. Timing only through a budget.

## What this slice builds, and what comes after

Built: the driver host's bring-up, the engine's per-session MMU, the
firmware's load and the boot handshake (vpu(3), board-test), and this
proposal. After the owner's ruling, in order: the class's directory and
`S/ctl` with a decoder session that returns a frame of an H.264 stream
the host's test makes, the ports' rings and pools, the sequence-change
flow, the encoder, the time-multiplexing of more sessions than LSIDs,
then the connection to the GPU and the display with the copies budget.

Second slice, built (video(3), video-soft(4)): the class's directory, `clone`,
`S/ctl` with its events, the ports' rings and pools registered a VMO at a
time, the timeline, the sequence-change flow, the encoder's side, and the
memory budget, in `drivers/video/lib`; served by a process over a software
test codec (`vxrle`, nothing like a standard) and tested by host tests and
boot-video; and served by vpu for the engine, where sessions are made, set up
and mapped to LSIDs and `start` is refused because no codec runs on the
engine. Differences from the text above, for the owner: the budget is one for
the device, because Node names no caller to charge; `alloc` and the cache
policy check are not built; the pool is registered one VMO to an `attach`.

Third slice, built (vpu(3), vpu-test(8)): the engine's H.264 decoder behind the class,
for 8-bit 4:2:0 streams in nv12, in `drivers/video/vpu` (`Codec.swift` and the lib's
`Decoder.swift`) and `drivers/video/lib` (an engine that works by itself:
`SessionEngine.isAsynchronous`, `submit`, `poll`, `flush`, `discard`; the session
gives each held buffer to it once and takes what it finished, from a polling
thread). The class's flow maps onto the firmware's as the owner's text above has
it: `sequence` is `FRAME_ALLOC_PARAM` and `SEQUENCE_PARAMETERS`, the answer
(`reuse`, or a new pool) is the `OUTPUT_FLUSH` the decoder waits for, a pool's
VMOs are pinned through the engine's BTI and mapped into the session's own
tables once, a frame's completion is the returned `FRAME` with its descriptor
and a fence, and `eos` is the end of stream's `BITSTREAM` coming back. Differences
from the text above: the frame's `sync` flag is not set (the firmware doesn't say
which frames are key frames); a port's buffers are mapped at the first submit, not
at registration; the client makes its VMOs write-combining and the host doesn't
check (`alloc` is still not built), and the host does the cache maintenance the
engine's non-coherence needs (cleans a bitstream buffer before queueing it, cleans and
invalidates a frame buffer when the firmware returns the frame: on the board, without
it, 64-byte lines of the last frame read as zeroes); there is no time-multiplexing, so a session
with no free slot refuses `start`. The check is vpu-test, which decodes a stream of
its own writing (`drivers/video/h264`: Baseline, every macroblock I_PCM, so the
output is the input's samples) and compares each frame byte for byte, run by
board-test.

Fourth slice, references (vpu-test(8)): the stream writer makes P pictures, all
skipped or mixing skipped and I_PCM macroblocks (their output is computable: a
skipped macroblock copies the one reference, every vector being zero), and
vpu-test decodes `ISMIMSMMISMS` on the board, 12 of 12 frames exact. It holds
each returned frame while three others come and compares it again when it
returns it (none changed), which is the class's rule that a frame is queued
again only when its client returns it. The firmware set neither REF_FRAME nor
DECODE_ONLY on any frame (the descriptors' flags were 8 throughout), so the
class's `reference` and `decode-only` flags were not seen on the board. No
deviation from the text above; encode is not begun.

Fifth slice, the H.264 encoder (vpu(3), vpu-test(8)): `start` of `codec h264 enc` runs `h264enc` on
the engine, the class's encoder side over the same session as the decoder with the ports the other
way round: frames in at `in` (region 1, planar NV12 `FRAME`s with the picture present), bitstream out
at `out` (region 0, empty `BITSTREAM`s the firmware fills), a returned bitstream buffer a completion
with a fence and `sync` for an I picture. Constant QP, Baseline or Main or High by `option profile`,
`level`, `qp`, `gop` (the P pictures after each I) and `frame-rate`. On the board, 160 by 144 at
Baseline level 3.0, QP 20, two P pictures after each I: SPS, PPS and the IDR slice in the first buffer and a P slice
in the next two, an IDR slice (type 5, no parameter sets repeated) in the fourth, 2197 bytes for six frames, and the engine's own decoder returned each picture
within 53.1 dB or better of its source (flat pictures 74.8 dB and exact). What the spec didn't say, as
the board showed it: the quantiser is `PARAM` type 2 with two words (types 12 to 14 with the
one word the spec gives them stop the session with `Wrong size of buffer param rate control qp`); the
size is the `FRAME`'s; the end of stream's `FRAME` isn't returned on the input ring, and the stream ends
with an empty bitstream buffer carrying EOS, which the host takes as the input's completion. Differences
from the text above: the class's `parameter` slots (rate, region of interest) are recorded, not sent;
`rate-control` takes only 0. The firmware's memory requests are now listed in the session's status
(a decoder's after `SEQUENCE_PARAMETERS`: one frame-buffer-region allocation of 200480 bytes for 160 by
144, which isn't one frame's 34560 and may hold the references; the encoder's, 89664).

## Open questions

For chinese-wall (`inbox/linlon-vpu-first-slice.md`): the first page of
an instance, the `-sum` variant's spelling, the memory repair block's
registers and the SCMI power domains' role on ACPI, which the first
board run settles or not.

The memory budget (the owner, 2026-12-03): one budget for the device
stays, as built in the second slice, rather than a charge to each
client. Charging a client needs Node to name its caller, which it
doesn't; until it does, the device's budget bounds what all its
sessions hold.
