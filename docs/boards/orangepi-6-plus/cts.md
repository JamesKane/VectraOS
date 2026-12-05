# The Vulkan CTS, as a report

The Khronos Vulkan CTS (vulkan-cts-1.4.5.5) run against our Vulkan layer over the core
(D174 §4: conformance is a report, not a claim; D205). The cases are a thinned subset of
the mustpass lists: `info`, `api`, `memory`, `compute`, `pipeline.monolithic`,
`renderpasses.dynamic_rendering` and `synchronization.basic`, 1361 cases in 12 shards
(`ports/vk-cts/cases.sh`). How to run it is vk-cts(8); the counts below are
`ports/vk-cts/report.sh`'s.

- **Not supported** is a case whose feature, format or extension the layer doesn't
  report: most of the subset, as the layer lists what it leaves out (vulkancore(2)).
- **Crash** is a `deqp-vk` that faulted in the case; **timeout** one still running
  after 30 s by itself. Under TCG a timeout may be the emulator's speed, not a hang.

## The board (Mali-G720, 2026-12-01)

On the Orange Pi 6 Plus, the layer over the core's Mali backend: 12 boots from its FreeBSD
(`ports/vk-cts/board-shards.sh`, shards of 120), 85 to 105 s each, the runner pausing after each
process so the 115200-baud console loses no record (none was dropped), every case begun.

Three rounds of fixes so far:

| run | pass | fail | not supported | crash |
|---|---:|---:|---:|---:|
| 2026-11-30, the first | 383 | 150 | 791 | 30 |
| 2026-12-01, entry points, format properties, pools, refusals | 477 | 66 | 803 | 8 |
| 2026-12-01, robust access, the 1.3 features and limits (below) | 507 | 64 | 775 | 8 |

The report below is the third run's. Two of its failures were fixed after it: the sparse buffer of
near 4 GiB (now out of device memory, and the case passes) and the cache-control pipeline (a sample
mask of no sample and restart of a list are no longer refused; a compatibility warning remains).
The two interpolation cases (`multisample_interpolation`, 16 samples) pass since the compiler took the
interpolation functions: see "The interpolation cases" below.

- **Gone since the first run:** the crashes through entry points the layer didn't give (device
  groups, external fence and semaphore properties, tool properties, descriptor set layout
  support); the empty `VkFormatProperties3`; descriptor pools counting each set twice; pipelines
  without a fragment stage, aliasing images, passes that suspend and resume, and attachments of
  unequal size refused; the Amber scripts the image lacked; `robustBufferAccess` and the mandatory
  1.3 features and limits (`info.device_features`, `device_mandatory_features`, `device_properties`
  and the inline uniform limits pass).
- **`memory.pipeline_barrier`**: fixed after this run. Its big draws (32768 indexed points, or a
  1 MiB vertex buffer) faulted the vertex/tiler run (an MMU translation fault, CS exception
  `DATA_INVALID_FAULT` 0x312) and lost the device: each pass wrote its own copy of the tiler heap
  descriptor, taking the allocation pointer back over memory an earlier pass of the same submit
  still used (07 §7.4: the hardware owns it after creation). The core now writes one descriptor
  for every pass; on the board all 92 cases of the group pass, with no fault.
- **Integer render targets**: fixed after this run. The pure integer formats (R8, RG8, RGBA8, R16, RG16,
  RGBA16, R32, RG32, RGBA32, signed and unsigned, and A2B10G10R10 UINT) are colour attachments of raw
  tiles, written Opaque, their clears draws of an integer shader. On the board, 120 cases of
  `image_clearing` with integer attachments went from 0 to 66 passes (the others are formats the
  test finds unsupported for transfer, and the four `cube_layers` cases, which fail as before), and
  `granularity` single and multi pass for the formats that crashed. A partial write mask or a logic operation on one
  is a blend shader of the raw tile (a blend equation is ignored: integer targets are never blended); 1D images
  and views are colour attachments (a row one texel high), which the integer formats' attachment support had
  turned the six 1D `clear_color_image` integer cases into not supported by; a pass with no attachment (what
  `granularity.in_render_pass` begins, with any format) is begun and ended without the core's pass; and A2B10G10R10
  SINT is a render target. On the board, at the change's commit, the cases of the pipeline groups `logic_op` and
  `blend` with integer formats (224): 144 pass, none fail, 80 are not supported (three-component and swapped
  BGR formats); 120 of the 1D integer `clear_color_image` cases: 70 pass, 50 not supported; and 120 of
  `granularity` (the whole of `in_render_pass` and the rest by name): 27 pass, none fail, 93 not supported (the
  formats that aren't attachments). Not driven: multisampled integer attachments (so no resolve of one).
- **Extended dynamic state**: fixed after this run (below).
- **Array, 3D and cube images in shaders**: fixed after this run (below).
- **The rest:** no registered driver id or conformance version,
  and the shader-compiler refusals (the interpolation functions are no longer among them).

### Copies between compressed and uncompressed images

`vkCmdCopyImage` between a compressed format and an uncompressed one (an ASTC, ETC2, EAC or BC block and
R32G32, R32G32B32A32 or R16G16B16A16 texel of its size) ended the command buffer in an error
(`VK_ERROR_UNKNOWN` at `vkEndCommandBuffer`): the core's list rules held a copy to formats of one class and
refused a compressed format against any other. Vulkan 1.1's rule is the size of the texel block, so the
rule now is: the same format, or colour formats whose blocks have the same size in bytes (a compressed
format against another, such as BC7 against ASTC 4x4, as well). A region's extent is in the source's
texels, so a compressed source of 16 by 16 texels in 4 by 4 blocks is 4 by 4 texels of an uncompressed
destination, and 4 by 4 texels of an uncompressed source are 4 by 4 blocks, 16 by 16 texels, of a
compressed destination; the destination's region is checked in its own texels and blocks (a last block past
the edge of a level ends at it). The kernel the copies run on (rows of the blocks' bytes) needed no change.
A view of an image is not a copy: a view's format keeps the class rule.

Custom shards of 120 cases from the mustpass's `core.image_to_image.all_formats.color` groups, on the board
before (the image of the earlier runs) and after (the change's image):

| shard | cases | before: pass / fail / not supported | after: pass / fail / not supported |
|---|---:|---|---|
| `2d_to_2d`, one side compressed, evenly spaced from 1968 | 120 | 0 / 96 / 24 | 96 / 0 / 24 |
| `2d_to_1d`, `2d_to_3d`, `1d_to_2d` and `3d_to_2d`, one side compressed | 120 | 0 / 48 / 72 | 48 / 0 / 72 |
| `2d_to_2d`, `1d_to_1d` and `3d_to_3d`, both sides compressed (other classes included) | 120 | 33 / 75 / 12 | 108 / 0 / 12 |

The 108 not supported cases are the device's own: 48 name a format the layer doesn't report for
transfer (R16G16B16A16 SNORM, USCALED, SSCALED and UNORM are the ones in the first shard), and 60 are the copies
between a 2D image and a 1D or 3D one, which the CTS runs only with `VK_KHR_maintenance5`, an extension the layer
doesn't offer.

### Clear of one attachment of several

A `clearAttachments` that clears one target of several writes the others with a descriptor in mode Off. On
the board that didn't zero them: loinnir-test's check clears an unsigned integer, a float and a signed
integer target, then each one alone, and every byte of the other two is as the first clear left it (2304
bytes, board-test passed). Nothing changed in the clears.

### The 16-bit packed formats, and 16-bit RGBA unorm, snorm and scaled

The core named none of R5G6B5, B5G6R5, R4G4B4A4, B4G4R4A4, A4R4G4B4, A4B4G4R4, R5G5B5A1, B5G5R5A1, A1R5G5B5 and
A1B5G5R5, so every case that names one was not supported and `api.info.format_properties` failed for the ones Vulkan
requires (R5G6B5, A1R5G5B5, B4G4R4A4). Ten formats are named now (`PixelFormat`, Vulkan's names lowercased) and
eight of them are what Vulkan asks of them on the Mali backend: sampled and filtered (valhall 05 section 5.2.2.1's
pairings of format index 64, 65 and 186 with the four component orders that make each format), colour attachments of
one sample that blend (the tile holds each as four bytes in the order red, green, blue, alpha, internal formats 5, 4
and 6, written back as R5G6B5, R4G4B4A4 and R5G5B5A1 through the target's channel swizzle, with no dithering, so a
stored value is the colour rounded to the field's width; the blend descriptor's memory format is the tile's own, 227,
233 and 225 in order RGBA; the clear word is packed undithered), and blitted from and into (the `blit` kernel stores
the fields). Copies, fills and clears of them are bytes. R5G5B5A1 and B5G5R5A1, whose alpha is the least significant
bit, are the two the hardware has no pairing for (05 section 5.2.2.1: the reference's table has none, and an order that
puts alpha first on the 5-5-5-1 format is untested): the device lists them for transfers alone, and says so
(`vulkancore(2)`, BUGS). R16G16B16A16 UNORM and SNORM are sampled, filtered and blitted (indices 188 and 124), and
USCALED and SSCALED are for transfers alone: the hardware has no index for scaled integers.

loinnir-test judges each packed format by Vulkan's layout, field by field: a clear and a copy out, a pass that
clears, draws a rectangle and a second pass that keeps the target and blends a half-transparent rectangle over both (the
blended region within one step of the field), a sampled texel of its own values read as floats, and a blit from rgba8
into it. A clear, draw or blit value that is a whole step of a field must be stored as it; between two steps the Mali
backend is held to the nearer, either at a tie (a 4-bit 0.3 is 4.5), and other devices to either, as Vulkan allows.
The board's 3392 fields passed board-test at bcae7918, together with the clears
of the four 16-bit formats and the sampling of unorm and snorm. The channel order of every format was right the first
time, including B4G4R4A4 and R4G4B4A4, whose swizzles move alpha to the lowest field.

Custom shards of at most 120 cases from the mustpass, those that name a packed format (`ports/vk-cts/cases.sh`'s
lists with the programs of those cases made by vk-build-programs), evenly spaced within each group, on the board before
(main's image at c25a15df) and after (bcae7918's):

| shard | cases | before: pass / fail / not supported | after: pass / fail / not supported |
|---|---:|---|---|
| A: `api.info.format_properties` and `api.format_feature_flags2` of the ten formats, 50 of `api.copy_and_blit` and 50 of `api.image_clearing` | 114 | 11 / 3 / 100 | 62 / 1 / 51 |
| B: `pipeline.monolithic` `blend` 30, `sampler` 30, `image` 25, `image_view` 15, `render_to_image` 20 | 120 | 0 / 8 / 112 | 45 / 19 / 56 |
| C: `api.copy_and_blit` of R16G16B16A16 SNORM, USCALED and SSCALED (and the scaled formats of other widths) | 120 | 1 / 0 / 119 | 2 / 0 / 118 |

Shard A's three failures before were `format_properties` of R5G6B5, A1R5G5B5 and B4G4R4A4; after, all seven
`format_properties` cases pass (R5G5B5A1 and B5G5R5A1 among them, with the transfer features alone), the seven
`format_feature_flags2` cases pass, 19 of the 25 `image_clearing` cases of each allocation pass, and 10 of the 50
`copy_and_blit` cases. The one failure is a linear `generate_mipmaps` blit of A1B5G5R5, whose
one-bit alpha the blit kernel rounds. The 51 not supported are what the device or the layer doesn't offer: formats the
core doesn't name (R8G8B8, R16 and RG16 UNORM and SNORM, the scaled formats of 8 and 16 bits and of the packed 32-bit
forms, 10-bit and 64-bit channels), `VK_KHR_maintenance5` (A1B5G5R5, and the 1D and 3D copies), `VK_EXT_filter_cubic`,
multisampled packed targets (the resolve by the copy kernel is of bytes, not fields), and the two formats that are
transfers only. Shard C's 118 not supported are the formats the core doesn't name (R16 and RG16, the scaled formats of the other widths and
the 32-bit packed ones), `VK_KHR_maintenance5` and `VK_EXT_filter_cubic`.

Shard B's 19 failures are none of them the packed formats' own: the same cases with R8G8B8A8 UNORM, run on the board
in the same image (the code R8G8B8A8 takes is unchanged), fail the same way. Thirteen are `VK_ERROR_FEATURE_NOT_PRESENT`
from the pipeline's construction (`vkPipelineConstructionUtil.cpp:176`) of the 2D array, 3D, cube and cube array views,
a refusal of the shader compiler or the layer's pipelines that the 8-bit case has too. Four are `Image mismatch` of 1D
array views (`sampler.view_type.1d_array`, `image.suballocation` separate `1d_array`, `image_view` `1d_array`), which
R8G8B8A8 UNORM gets wrong as well: 1D array images are wrong whatever the format, so not this change's. Two are
`border_swizzle`: their `createImage` fails with `VK_ERROR_FEATURE_NOT_PRESENT` for the case's own render target of
R32G32B32A32 SFLOAT (the layer logs `a render target of rgba32float`), which no format of the sampled image changes; the
backend draws only into the 8-bit RGBA formats and the integers.

### Extended dynamic state

The layer gave out Vulkan 1.3's dynamic state commands and failed the command buffer at its end, and
`VK_EXT_extended_dynamic_state`, `_2` and `_3` were not offered. The state a draw's own descriptors hold is now
the pass's to set between draws on Mali (`extendedDynamicState`: the cull mode, front face, topology of the
pipeline's class, depth test, write and compare, stencil test and operations, rasterizer discard, depth bias
enable, primitive restart, the logic operation and its enable, depth clamp, sample mask, alpha to coverage, and
each target's blend enable, equation and write mask), the viewports and scissors may be set with a count, and a
binding's stride may be vkCmdBindVertexBuffers2's.

The group is `dEQP-VK.pipeline.monolithic.extended_dynamic_state` (4027 cases, 1733 of them mesh shaders, which the
layer doesn't offer; the other 2294 in nine subgroups). Two custom shards of 115 and 104 cases, 13 of each
subgroup evenly spaced in the mustpass's order and 13 more of what was left, run on the board twice from the
same tree: with `extendedDynamicState` off in the Mali backend (what the layer was) and on (commit 8b7f32a3).
The cases' programs were made on the host by vk-build-programs (`ports/vk-cts/programs.sh`'s step, for these
cases alone), the cases of a shard about 10 s, every case begun.

| run | cases | pass | fail | not supported | crash |
|---|---:|---:|---:|---:|---:|
| before: 115 and 104 cases | 219 | 16 | 97 | 106 | 0 |
| after | 219 | 133 | 0 | 86 | 0 |

Before, the 97 failures are all `VK_ERROR_FEATURE_NOT_PRESENT` from a pipeline that names a dynamic state. After,
none fail; the 86 not supported are what the layer doesn't take or the device lacks: advanced blend (16), the
rasterization sample count (14: the pass's), line rasterization and stipple (12), coverage to colour (6), patch control
points (6), conservative rasterization (5), transform feedback (4: the rasterization stream), depth clip enable (4),
polygon mode (4: `fillModeNonSolid` is off), mixed-attachment samples (4), vertex input dynamic state (3), sample
locations (2), and one each of the shading rate image, the representative fragment test, mesh shaders, the float depth
bias representation, exact depth bias and the depth bounds test. The passes include the stride cases
(`stride_with_offset`), the colour write masks, the depth and stencil states, the topologies, the scissors and the
viewports, between pipelines, before draws, after pipelines and from the start of a command buffer. Not run:
`dEQP-VK.dynamic_state.*` (671 cases of the older dynamic state: the subset's test package leaves that group out, so
`deqp-vk` has none of it; adding it is a change to patch 0001, `sources.txt` and `cases.sh`).

### Array, 3D and cube images in shaders

Two causes, found by reading the layer's log and by loinnir-test's reads on the board.

**The refusal.** A pipeline whose shader samples a 2D array, a 3D or a cube image ended in
`VK_ERROR_FEATURE_NOT_PRESENT` at `vkPipelineConstructionUtil.cpp:176`, with the layer's own line before it
(`vulkan-core: unsupported: an arrayed image`, `a 3D image`, `a cube image`): the lowering took only 1D and 2D
images from the heap, though the core's texture descriptors, the compiler's `tex` forms and loinnir-test's `volume` and
`cube` already did the rest. The lowering now takes an image of any dimension (1D, 2D, 3D, cube, the 1D, 2D and
cube ones arrayed) sampled, fetched or asked its size; robust image access bounds a fetch of a 2D array and a 3D image with the
layer or depth in the bound. A 3D or cube image as a storage image stays refused by name (the compiler's storage accesses are 1D
and 2D); so do a multisampled image and a depth-compare one (`a depth image`).

**The layer.** An arrayed image was read at layer 0 whatever the layer: 1D arrays, 2D arrays and cube arrays. The
compiler rounded the layer coordinate to an integer and gave that as the array word; loinnir-test's probes on the
board (a layer word of the float's own bits read right, an integer one read as layer 0, a fetch's integer layer read
right) say the texture unit takes a *sample's* array word as a float, rounds it to the nearest layer (ties to even: 0.5, 1.5 and
2.5 read layers 0, 2 and 2) and clamps it to the array (-1.7 read layer 0, 9.2 the last), as a fetch's is an integer. The compiler
now gives the coordinate as it is. valhall 12b.5.1 calls the word "32-bit unsigned integer"; for a sample it is not on the G720
(that table is to be corrected). A 1D array is not otherwise different: loinnir-test's first copy of one
filled only layer 0 because the whole-level copy is of one layer, and a copy of the three layers, a sample, a fetch and a view of each
layer read right.

Custom shards of at most 120 cases from the mustpass, five view types (1d_array, 2d_array, 3d, cube, cube_array), formats
r8g8b8a8_unorm, r8g8b8a8_uint, r8g8b8a8_snorm, b8g8r8a8_srgb, r16g16b16a16_sfloat and r32g32b32a32_sfloat, 24 cases of
each view type evenly spaced in the mustpass's order; on the board before (main's image at 613e56e0, built clean) and after
(this change's image at its last code commit, built clean):

| shard | cases | before: pass / fail / not supported | after: pass / fail / not supported |
|---|---:|---|---|
| `sampler.view_type` | 120 | 0 / 66 / 54 | 56 / 10 / 54 |
| `image.suballocation` (separate and combined) | 120 | 0 / 72 / 48 | 72 / 0 / 48 (run after the power-cycle, same image) |
| `image_view.view_type` | 120 | 120 / 0 / 0 | not run (the board hung, below) |

Before, the 66 failures of the sampler shard were 44 refusals (15 each of 2D array and 3D, 7 each of cube and cube
array) and 15 `Image mismatch` of 1D array views, and 7 `createSampler`
failures; the image shard's were 60 refusals and 12 `Image mismatch` of 1D arrays. After, every 1D array, 2D array, 3D, cube and
cube array case that is not a case below passes. The 10 that fail are none of them arrays': seven are
`VK_ERROR_FEATURE_NOT_PRESENT` from `vkCreateSampler` of a sampler whose minification and magnification filters differ
(`samplerMinMagFilters`, which the Mali backend leaves off until the board has judged it), and three
(`mipmap.linear.lod.select_bias_2_1`, of 1D array, 2D array and 3D alike) are `Image mismatch` of a linear mipmap filter with a
level bias, which is not an array's. The `image_view` shard passed
before, all 120 (2D array, 3D, cube and 1D array among them): a 2D array's `component_swizzle` of r8g8b8a8_unorm,
which the packed-format section recorded as refused, passed here before the change, and why is not settled (the 1D array's
`lod_mip_levels_base_array_layer` was not among the sampled cases). The 54 not supported are `VK_EXT_sampler_filter_minmax`
(the formats' reduction) and the formats the device doesn't take.

loinnir-test judges, on the board, a 4 by 4 texture of four layers cleared one colour each: a sample, a fetch and a 2D view
of each layer, a view of layers 1 and 2, and layer coordinates -1.7, 0.4, 1.6 and 9.2 (exact); and a 1D array of three
layers of eight texels uploaded by a copy: a sample, a fetch and a 1D view of each layer (exact). It failed before the layer
was given as a float (each tile read layer 0), and board-test passed after it. The refusals' fix has host tests (a cube, a
2D array and a 3D image lowered, compiled and validated, a fetch of a 2D array bounded by robust image access, a 3D storage image
refused by name).

The board hung at the reset that ends a run (the console ends at `PSCI SYSTEM_RESET`, nothing answers its address) after the
sampler shard's run, so the image and image_view shards' runs after the change, and a shard of the cases the work item names
(`image_view` of r8g8b8a8_unorm across the view types, the sampler's `select_bias_3_1`, `image.suballocation` sizes `13x1_array_of_3`,
`512x1_array_of_3`, `13x13_array_of_3`), were not made: the owner power-cycles it. After the power-cycle the image shard ran from the same image (72 passed, none failed); the board then reset back into FreeBSD, whose loader ran, and FreeBSD never answered, so the image_view shard and the named cases are still not run.

### Separate filters, the float targets and the level of detail

Four gaps the last runs found, in the order of the work item.

**Separate minification and magnification filters.** `vkCreateSampler` of a sampler whose two filters differ was refused
(`samplerMinMagFilters`, left off until the board had judged it). The descriptor has a bit of its own for each filter (valhall
03 section 3.7: minify nearest, magnify nearest), the backend wrote them already, and loinnir-test had been running its case with
the feature forced on: so the feature is on, and the probe that forced it (`probeEnableResources`) is gone. Every `mag_filter.linear`
and `min_filter.linear` case of the six view types now passes (24 refusals before), among them the quads a triangle's diagonal
crosses, which the CTS draws.

**Depth comparison samplers.** The lowering refused any image whose SPIR-V type has Depth set (`a depth image`). The core's
samplers take the comparison (`compareEnable`, `compareOp`, the eight functions judged by loinnir-test since the resource cases
began) and the compiler lowers `OpImageSampleDref*` to the texture instruction's compare form; only the refusal stood between them.
It is gone; a host test lowers, compiles and validates a `sampler2DShadow` program, and loinnir-test judges a linear comparison
sampler on a uniform depth beside its nearest ones. The CTS package of the subset has no case of it: `texture.shadow` is in the
`texture` group, which `deqp-vk` does not build, and no `pipeline.monolithic` case compares.

**32-bit float colour attachments.** `border_swizzle`'s every case that is not refused for another reason draws into its own
R32G32B32A32 SFLOAT target, which the backend refused (`a render target of rgba32float`). R32, RG32 and RGBA32 float are now
raw targets as the integer formats are (valhall 05 section 5.3.6): the tile is RAW32, RAW64 or RAW128, the blend descriptor's
memory format R32F, RG32F or RGBA32F (167, 175, 191), the shader's floats go in through the blend instruction's `f32` register
format (the identity there), the clear words of a pass are the channels' bits (08 section 8.7.2), a clear of attachments is a
float draw, a kept target is loaded by the float frame shader, and a partial write mask is a blend shader that loads the
destination as floats. They are not blended (an equation is ignored, a logic operation does not apply), one sample a pixel. The
16-bit floats are not made. loinnir-test clears each format to floats that need all 32 bits, draws, keeps the target and draws
again, then draws under a mask of red and blue: every component judged (the clears exactly, the draws within 1e-5). It passed on
the board at the first image that had it.

**The linear-mipmap level of detail.** `mipmap.*.lod.select_bias_2_1` (bias 5, maximum 2.1, level 0, sampled by
`texture()`) fails with `Image mismatch` in every view type, format and both mip modes, and is the only case of the `lod` group
that does: the others (a minimum, a maximum, a bias with `textureLod`) pass. The cause is not the bias or the clamp. loinnir-test
judges, on the board, a bias of 2, a minimum of 3, a bias of 5 under a maximum of 2.1 (nearest: level 2; linear: nine tenths of
level 2 and a tenth of level 3) and a bias of 1.5, by a constant 0.0 level, by the level of a quad's derivatives (one texel to a
pixel) and on a 16 by 16 texture minified two to one, and all read right, exactly or within 4, in every pixel the diagonal of the
quad's two triangles does not cross. On the pixels it crosses (a 2 by 2 quad whose pixels belong to both triangles) the level read
is level 0: the first three, at the tile's corner (6, 0), (7, 0) and (6, 1) of an 8 by 8 tile, read red where level 2 (blue) or level
1 (green) was asked for. A bias of 5 under a maximum of 2.1 clamps to level 2.1 whatever a sane level is, so only a level of detail
that is very negative there (and clamped to the minimum 0) fits the CTS's mismatch, and fits that no other case of the group
changes: a minimum or a limit that clamps is the same from a bad level, and `textureLod` has no derivatives. So the level of detail
from the derivatives of a quad that two triangles share was wrong, which is not the sampler's descriptor's. A constant level zero
takes the sampler's bias as a variable zero does (no change was needed: the compiler's `none` mode applies it).

**The cause and the fix.** The shader program descriptor's "requires helper threads" bit (word 0 bit 28; valhall 04 section
4.2.5) was clear, as the reference driver leaves it for a shader that only takes derivatives (its policy sets it for a barrier
alone), and the compiler's shaders carry no discard flow, so by the spec's reading the helper lanes live to the end. On the board
they don't: with the bit clear a quad that two triangles share read level 0 and a coordinate's derivative wrong (loinnir-test, a
probe of both settings in one run: 16 of the 34 pixels of the diagonal's quads read another level and 2 a derivative wrong, none
off the diagonal; with the bit set, none of either). The backend now says which fragment shaders need helpers (a texture
instruction whose level is computed, a `TEX_GRADIENT` of coordinates, `CLPER`, `WMASK`: the reference's own list, `bi_instr_uses_helpers`)
and the descriptor of such a shader sets the bit; the others leave it clear. Why the reference needs no bit for derivatives is not
known (its descriptors may be set otherwise than ours); the board's answer is what is built.

Custom shards of at most 120 cases from the mustpass, on the board before (main's image at 6391d4c6, built clean) and after (the
image of dbea47d4, built clean, which is main's code; the last column from the image of the commit that sets the bit, built clean; both from this tree's `esp-board-vkcts` with the shard's list as its `lib/vk-cts/shard`):

| shard | cases | before: pass / fail / not supported | after: pass / fail / not supported |
|---|---:|---|---|
| A: `pipeline.monolithic.sampler.view_type` of r8g8b8a8_unorm, `mag_filter` and `min_filter` (linear and nearest) and `mipmap.{linear,nearest}.lod` (7 each), the view types 1d, 1d_array, 2d, 2d_array, 3d, cube | 108 | 84 / 24 / 0 | 96 / 12 / 0, then 108 / 0 / 0 with the helper threads |
| B: `sampler.border_swizzle`, 60 evenly spaced, and `sampler.exact_sampling`, 60 | 120 | 14 / 7 / 99 | 24 / 0 / 96 |
| C: the same groups as A for r16g16b16a16_sfloat, d32_sfloat, r8_unorm and r32g32b32a32_sfloat, on 2d, 3d and 1d_array (every sixth case left out) | 120 | 96 / 24 / 0 | 112 / 8 / 0, then 120 / 0 / 0 with the helper threads |

Shard A's 24 failures before were 12 `createSampler` refusals and 12 `select_bias_2_1`; after the first change the 12 that
remained were the `select_bias_2_1` of each view type in both mip modes, and with the helper threads (below) none. Shard B's seven failures before were all `createImage` of the float target
(`border_swizzle` of a8b8g8r8, b5g6r5, r16g16, r16g16b16a16 unorm, r8 snorm, r8 unorm and r8g8b8a8 unorm), none after; three more
cases that were not supported now pass. Shard C's 24 failures were 16 refusals and 8 `select_bias_2_1`; the 8 remained after
the first change (the nearest-mip case of r16g16b16a16_sfloat, d32_sfloat and r8_unorm on 2d and 3d, and of r16g16b16a16_sfloat and
r8_unorm on 1d_array) and are gone with the helper threads. The after run is one boot of the three lists in one shard (348 cases, 35 batches, none unfinished or killed); the
before runs are three boots, one for each list. board-test passed on the board at dbea47d4's image.

### The interpolation cases

The report's subset holds two of the 247 cases of `pipeline.monolithic.multisample_interpolation`
(the thinning of `cases.sh` leaves 5 of each group of three names, then 100 of the family). The
whole group was run on the board from its own shards (two boots of 124 and 123 cases, 12 s each), with
the programs of those cases made on the host as `programs.sh` does, before the change (the previous
image) and after (the image at the compiler's commit):

| run | cases | pass | fail | not supported |
|---|---:|---:|---:|---:|
| before | 247 | 8 | 159 | 80 |
| after | 247 | 167 | 0 | 80 |

The 80 not supported are the sample counts 32 and 64, which the device doesn't have (its largest is
16). The 8 that passed before are the ones that never name an interpolation function or a Sample
input. The report's two cases (`samples_16`) pass too. What the group needed of the compiler: the
GLSL.std.450 functions InterpolateAtCentroid, InterpolateAtSample and InterpolateAtOffset (on a
vector, on an element of an input array and on a component, constant or computed), the Sample
decoration, and arrays of vectors as inputs and outputs. The device reports -0.5, 0.5 less 1/256
and 8 bits for the interpolation offsets (`minInterpolationOffset`, `maxInterpolationOffset`,
`subPixelInterpolationOffsetBits`).

### Totals by group

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api | 853 | 337 | 18 | 487 | 7 | 4 | 0 | 0 |
| compute | 111 | 15 | 1 | 93 | 0 | 2 | 0 | 0 |
| info | 19 | 17 | 0 | 2 | 0 | 0 | 0 | 0 |
| memory | 238 | 103 | 33 | 102 | 0 | 0 | 0 | 0 |
| pipeline | 100 | 17 | 12 | 70 | 0 | 1 | 0 | 0 |
| renderpasses | 20 | 0 | 0 | 19 | 0 | 1 | 0 | 0 |
| synchronization | 20 | 18 | 0 | 2 | 0 | 0 | 0 | 0 |
| **all** | 1361 | 507 | 64 | 775 | 7 | 8 | 0 | 0 |

### By group of two names

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api.buffer | 18 | 15 | 0 | 3 | 0 | 0 | 0 | 0 |
| api.buffer_marker | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.buffer_memory_requirements | 30 | 5 | 1 | 24 | 0 | 0 | 0 | 0 |
| api.buffer_view | 10 | 1 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.command_buffers | 100 | 37 | 4 | 59 | 0 | 0 | 0 | 0 |
| api.copy_and_blit | 40 | 4 | 1 | 35 | 0 | 0 | 0 | 0 |
| api.debug_utils | 3 | 0 | 0 | 3 | 0 | 0 | 0 | 0 |
| api.descriptor_pool | 6 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.descriptor_set | 6 | 4 | 1 | 1 | 0 | 0 | 0 | 0 |
| api.device_drm_properties | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.device_init | 30 | 21 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.driver_properties | 5 | 3 | 2 | 0 | 0 | 0 | 0 | 0 |
| api.ds_color_copy | 100 | 0 | 0 | 100 | 0 | 0 | 0 | 0 |
| api.extension_duplicates | 4 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.external | 15 | 1 | 0 | 14 | 0 | 0 | 0 | 0 |
| api.fill_and_update_buffer | 15 | 10 | 0 | 5 | 0 | 0 | 0 | 0 |
| api.format_feature_flags2 | 100 | 100 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.fragment_shader_output | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.frame_boundary | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.get_device_proc_addr | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| api.get_memory_commitment | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.granularity | 25 | 0 | 0 | 25 | 0 | 0 | 0 | 0 |
| api.image_clearing | 10 | 4 | 0 | 6 | 0 | 0 | 0 | 0 |
| api.image_compression_control | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.info | 57 | 39 | 1 | 17 | 0 | 0 | 0 | 0 |
| api.invariance | 3 | 3 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.maintenance3_check | 100 | 1 | 0 | 99 | 0 | 0 | 0 | 0 |
| api.maintenance5 | 9 | 0 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.maintenance6_check | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.maintenance7 | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.null_handle | 24 | 23 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.object_management | 55 | 39 | 6 | 0 | 7 | 3 | 0 | 0 |
| api.performance_counters_by_region | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.pipeline | 9 | 8 | 0 | 0 | 0 | 1 | 0 | 0 |
| api.smoke | 6 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.tooling_info | 2 | 2 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.version_check | 3 | 1 | 1 | 1 | 0 | 0 | 0 | 0 |
| compute.pipeline | 37 | 15 | 1 | 19 | 0 | 2 | 0 | 0 |
| compute.shader_object_binary | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| compute.shader_object_spirv | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| info.build | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_features | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_group_peer_memory_features | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| info.device_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_mandatory_features | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_memory_budget | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| info.device_memory_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_no_khx_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_queue_family_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extension_device_functions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.memory_limits | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.physical_device_groups | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.physical_devices | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.platform | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.address_binding_report | 5 | 0 | 0 | 5 | 0 | 0 | 0 | 0 |
| memory.allocation | 10 | 10 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.binding | 25 | 7 | 3 | 15 | 0 | 0 | 0 | 0 |
| memory.concurrent_access | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.decompression | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.device_group_allocation | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.device_memory_report | 11 | 0 | 0 | 11 | 0 | 0 | 0 | 0 |
| memory.external_memory_acquire_unmodified | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.external_memory_host | 8 | 0 | 0 | 8 | 0 | 0 | 0 | 0 |
| memory.mapping | 10 | 6 | 0 | 4 | 0 | 0 | 0 | 0 |
| memory.pageable_allocation | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.pipeline_barrier | 92 | 62 | 30 | 0 | 0 | 0 | 0 | 0 |
| memory.requirements | 26 | 17 | 0 | 9 | 0 | 0 | 0 | 0 |
| memory.zero_initialize_device_memory | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| pipeline.monolithic | 100 | 17 | 12 | 70 | 0 | 1 | 0 | 0 |
| renderpasses.dynamic_rendering | 20 | 0 | 0 | 19 | 0 | 1 | 0 | 0 |
| synchronization.basic | 20 | 18 | 0 | 2 | 0 | 0 | 0 | 0 |
| **all** | 1361 | 507 | 64 | 775 | 7 | 8 | 0 | 0 |

### Cases that did not pass

Failed, errored, crashed or timed out (what the console said, and for a crash or timeout where the process ended):

- `dEQP-VK.api.buffer_memory_requirements.create_sparse_binding_sparse_residency.ext_mem_flags_included.method1.size_req_storage_usage_bits` Fail: vk.createBuffer(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:264
- `dEQP-VK.api.command_buffers.record_many_draws_primary_2` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_1` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_2` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.command_buffers.render_pass_continue_no_fb` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.api.copy_and_blit.dedicated_allocation.image_to_image.all_formats.color.2d_to_2d.bc7_unorm_block.r32g32b32a32_uint.general_optimal` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_lifetime.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtil.cpp:36
- `dEQP-VK.api.driver_properties.conformance_version` Fail: Wrong driver conformance version (older than used API version) at vktApiDriverPropertiesTests.cpp:107
- `dEQP-VK.api.driver_properties.driver_id_match` Fail: Driver ID did not match any known driver at vktApiDriverPropertiesTests.cpp:74
- `dEQP-VK.api.get_device_proc_addr.non_enabled` Fail: Fail
- `dEQP-VK.api.info.format_properties.a1r5g5b5_unorm_pack16` Fail: optimalTilingFeatures: required: VK_FORMAT_FEATURE_BLIT_DST_BIT|VK_FORMAT_FEATURE_BLIT_SRC_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT|VK_FORMAT_FEATURE_SAMPLED_IMA
- `dEQP-VK.api.object_management.max_concurrent.image_view_2d` Fail: vk.createImageView(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:404
- `dEQP-VK.api.object_management.multithreaded_per_thread_resources.image_view_2d` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.multithreaded_shared_resources.descriptor_pool` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.multithreaded_shared_resources.image_view_2d` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.private_data.buffer_storage_large` Fail: vk.createDevice(physicalDevice, pCreateInfo, pAllocator, &object): VK_ERROR_EXTENSION_NOT_PRESENT at vkRefUtilImpl.inl:334
- `dEQP-VK.api.object_management.private_data.command_pool` Fail: vk.createDevice(physicalDevice, pCreateInfo, pAllocator, &object): VK_ERROR_EXTENSION_NOT_PRESENT at vkRefUtilImpl.inl:334
- `dEQP-VK.api.object_management.private_data.device_memory_small` Fail: vk.createDevice(physicalDevice, pCreateInfo, pAllocator, &object): VK_ERROR_EXTENSION_NOT_PRESENT at vkRefUtilImpl.inl:334
- `dEQP-VK.api.object_management.private_data.image_3d` Fail: vk.createDevice(physicalDevice, pCreateInfo, pAllocator, &object): VK_ERROR_EXTENSION_NOT_PRESENT at vkRefUtilImpl.inl:334
- `dEQP-VK.api.object_management.private_data.pipeline_cache` Fail: vk.createDevice(physicalDevice, pCreateInfo, pAllocator, &object): VK_ERROR_EXTENSION_NOT_PRESENT at vkRefUtilImpl.inl:334
- `dEQP-VK.api.pipeline.pipeline_invalid_pointers_unused_structs.graphics` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.version_check.entry_points` Fail: Fail
- `dEQP-VK.compute.pipeline.basic.atomic_barrier_sum_small` Fail: Fail
- `dEQP-VK.compute.pipeline.device_group.device_index` Crash: process ended (252) with the case unfinished
- `dEQP-VK.compute.pipeline.device_group.dispatch_base` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.binding.aliasing.suballocated.image_257_33` Fail: Failed
- `dEQP-VK.memory.binding.aliasing.suballocated.image_33_33` Fail: Failed
- `dEQP-VK.memory.binding.aliasing.suballocated.image_8_33` Fail: Failed
- `dEQP-VK.memory.pipeline_barrier.all_device.1048576_vertex_buffer_stride_2` Fail: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:9627
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_2` Fail: 5:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_4` Fail: 5:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.all.1024_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.all.65536_vertex_buffer_stride_4` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_read_transfer_dst.1048576` Fail: 16:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_write_index_buffer.1048576` Fail: 11:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.host_write_index_buffer.65536` Fail: 11:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_buffer.1048576` Fail: 9:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_texel_buffer.1048576` Fail: 9:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_write_storage_texel_buffer.65536` Fail: 9:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_buffer.1048576` Fail: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:9627
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_texel_buffer.1048576` Fail: 9:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_texel_buffer.65536` Fail: 9:SubmitCommandBuffer failed to verify, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 11:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_image_sampled.1024` Fail: 24:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_image_sampled.1048576` Fail: 24:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_index_buffer.1024` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_index_buffer.1048576` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_buffer.1024` Fail: 8:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_image.1024` Fail: 2:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_image.1048576` Fail: 6:DeviceWaitIdle failed to execute, got exception: vkd.deviceWaitIdle(device): VK_ERROR_UNKNOWN at vktMemoryPipelineBarrierTests.cpp:1893
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_texel_buffer.1024` Fail: 8:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_storage_texel_buffer.1048576` Fail: 8:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_buffer.1024` Fail: 7:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_uniform_texel_buffer.1024` Fail: 8:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 13:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.memory.pipeline_barrier.transfer_src_transfer_dst.8192` Fail: 22:SubmitCommandBuffer failed to prepare, got exception: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_DEVICE_LOST at vkCmdUtil.cpp:334
- `dEQP-VK.pipeline.monolithic.creation_cache_control.graphics_pipelines.duplicate_single_recreate_explicit_caching` InternalError: Pipeline creation returned an error result: VK_ERROR_UNKNOWN at vktPipelineCreationCacheControlTests.cpp:111
- `dEQP-VK.pipeline.monolithic.empty_fs.masked_samples` Crash: process ended (252) with the case unfinished
- `dEQP-VK.pipeline.monolithic.extended_dynamic_state.before_good_static.stencil_state_extra_pipeline_face_both_dual_lt_dec_wrap_clear_1_ref_0_pass` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.framebuffer_attachment.diff_attachments_2d_32x32_48x48` Fail: vk.queueSubmit(queue, 1u, &submitInfo, *fence): VK_ERROR_FEATURE_NOT_PRESENT at vkCmdUtil.cpp:334
- `dEQP-VK.pipeline.monolithic.image.suballocation.sampling_type.separate.view_type.1d_array.format.r16g16_uint.count_1.size.13x1_array_of_3` Fail: Image mismatch
- `dEQP-VK.pipeline.monolithic.misc.array_of_structs_interface` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.misc.no_rendering` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.multisample_interpolation.centroid_interpolation_consistency.all_components.128_128_1.samples_16` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.multisample_interpolation.sample_interpolate_at_distinct_values.128_128_1.samples_16` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.render_to_image.dedicated_allocation.3d.mipmap.r16g16_sint` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.pipeline.monolithic.sampler.view_type.2d_array.format.astc_6x5_unorm_block.mipmap.linear.lod.select_bias_2_5` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.timestamp.basic_graphics_tests.all_graphics_stage_out_of_render_pass_host_query_reset` Fail: QueryPoolResults incorrect reset
- `dEQP-VK.pipeline.monolithic.timestamp.transfer_tests.host_stage_with_copy_buffer_method_host_query_reset_with_availability_bit` Fail: QueryPoolResults incorrect reset
- `dEQP-VK.renderpasses.dynamic_rendering.primary_cmd_buff.basic.2_cmdbuffers_resuming` Crash: process ended (252) with the case unfinished

### Quality warnings

- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.compute_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.graphics_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.buffer_storage_large`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.descriptor_pool`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.fence_signaled`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.image_view_2d_arr`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.pipeline_cache`: Allocation callbacks not called

### The consoles

No debuglog record was dropped while the cases ran.

## The board, the full run at 29dfc23e (2026-12-03)

One run of every shard on the board at main 29dfc23e, after the fixes below the f2d0ac39 run (12 boots of 120 cases from
its FreeBSD; every case begun): 587 of the 1361 cases pass, 2 fail, 764 are not supported, 8 pass with a quality warning
and none crash.

| group | cases | pass | fail | not supported | quality warning | crash |
|---|---:|---:|---:|---:|---:|---:|
| api | 853 | 366 | 2 | 478 | 7 | 0 |
| compute | 111 | 18 | 0 | 93 | 0 | 0 |
| info | 19 | 17 | 0 | 2 | 0 | 0 |
| memory | 238 | 136 | 0 | 102 | 0 | 0 |
| pipeline | 100 | 31 | 0 | 68 | 1 | 0 |
| renderpasses | 20 | 1 | 0 | 19 | 0 | 0 |
| synchronization | 20 | 18 | 0 | 2 | 0 | 0 |
| **all** | 1361 | 587 | 2 | 764 | 8 | 0 |

The two failures are `api.driver_properties.driver_id_match` and `.conformance_version`, by choice: the driver has no
registered driver ID and has not been through conformance, so it claims neither (its name is "VectraOS Mali").

## The board, the full run at f2d0ac39 (2026-12-02)

One run of every shard on the board at main f2d0ac39 (12 boots of 120 cases from its FreeBSD, as above; no console
record was dropped, every case begun): 555 of the 1361 cases pass, 26 fail, 764 are not supported, 8 pass with a quality
warning and 8 crash.

| group | cases | pass | fail | not supported | quality warning | crash |
|---|---:|---:|---:|---:|---:|---:|
| api | 853 | 348 | 16 | 478 | 7 | 4 |
| compute | 111 | 15 | 1 | 93 | 0 | 2 |
| info | 19 | 17 | 0 | 2 | 0 | 0 |
| memory | 238 | 133 | 3 | 102 | 0 | 0 |
| pipeline | 100 | 24 | 6 | 68 | 1 | 1 |
| renderpasses | 20 | 0 | 0 | 19 | 0 | 1 |
| synchronization | 20 | 18 | 0 | 2 | 0 | 0 |
| **all** | 1361 | 555 | 26 | 764 | 8 | 8 |

What the 34 failures and crashes are:

- the layer's own: the five `private_data` cases (the extension was not listed), `get_device_proc_addr.non_enabled` and
  `version_check.entry_points` (a device was given the commands of extensions it was made without, and extensions the layer
  lists lacked commands), the two `driver_properties` cases, `info.image_format_properties.1d.linear.a1r5g5b5_unorm_pack16`,
  the two `timestamp` cases that reset a query pool from the host, `render_pass_continue_no_fb`,
  `descriptor_set_layout_lifetime.graphics` and `max_concurrent.image_view_2d`;
- the crashes: the three multithreaded `object_management` cases (`image_view_2d` twice, `descriptor_pool`: threads in
  the Mali backend's tables), the two `device_group` cases of `compute.pipeline` (a physical device called through the
  loader before it had enumerated one), `pipeline_invalid_pointers_unused_structs.graphics` (states a discarding pipeline
  ignores were read), `empty_fs.masked_samples` and the dynamic rendering `2_cmdbuffers_resuming` (a pipeline with no colour
  attachment, which the Mali backend indexed);
- the compiler's and the pipelines' refusals: the three `record_many_draws` cases, `misc.array_of_structs_interface`,
  `misc.no_rendering`, `framebuffer_attachment.diff_attachments_2d_32x32_48x48`, `render_to_image` 3D `r16g16_sint`,
  `compute.pipeline.basic.atomic_barrier_sum_small` and `memory.binding.aliasing.suballocated` (three cases).

### The layer's bugs and crashes of that run, before and after

One custom shard of 56 cases (`ports/vk-cts/board-shards.sh`'s boot with a list of our own: the 34 failures and crashes
the layer owns, with the cases beside them that the changes could touch: the other `multithreaded`, `private_data`,
`timestamp`, `pipeline_layout` and `descriptor_set` cases), on the board, from main's image at f2d0ac39 and from this
change's, each in one boot:

| | pass | fail | resource error | not supported | crash |
|---|---:|---:|---:|---:|---:|
| before (f2d0ac39) | 27 | 15 | 0 | 6 | 8 |
| after | 43 | 6 | 1 | 6 | 0 |

What changed:

- **Threads.** The Mali backend's tables, its heap, its retired regions and the client's buffer table have no lock, and the
  three `multithreaded` cases that crashed (`GPUClient`'s `destroyBuffer`, the backend's `reclaim`) had threads in them.
  The layer's device is now a `SerialDevice` (gpucore(2)): one lock for each call of the device and of its queue, and a
  second for the layer's own heap slots and lists of work in flight. All 15 `multithreaded` cases pass.
- **Device groups.** `compute.pipeline.device_group` crashed calling through a physical device the loader had not given a
  table to (`vkEnumeratePhysicalDeviceGroups` gives the driver's handle, which the loader tabled only when an
  application enumerated devices first). The loader now tables a driver's physical devices when it makes the instance.
  The two cases now end at the layer's refusals: `dispatch_base` (a dispatch from a base workgroup) and `device_index`
  (the compiler's front end has no `DeviceGroup` capability).
- **Pipelines.** `pipeline_invalid_pointers_unused_structs.graphics` read states a pipeline that discards rasterization
  ignores (viewport, multisample, depth and stencil, colour blend) and the tessellation state of a pipeline with no
  tessellation. `empty_fs.masked_samples` and `2_cmdbuffers_resuming` indexed the first colour attachment of a pipeline that
  has none (the Mali backend's blend descriptors and fragment outputs are made for one): the backend now refuses such a
  pipeline, and the two cases end in `VK_ERROR_FEATURE_NOT_PRESENT`. A pipeline for a pass of no attachment
  (`descriptor_set_layout_lifetime.graphics`) is made without the core, and a draw with it is skipped where it discards.
- **Entry points and extensions.** `vkGetDeviceProcAddr` as the loader reaches it gave every command; it now gives an
  extension's only to a device made with it (`get_device_proc_addr.non_enabled`); every extension the layer lists has
  every command (`version_check.entry_points`); `VK_EXT_private_data` is listed (the five `private_data` cases).
- **Queries.** A query has no result until a submitted buffer writes it, and none after a reset
  (`vkResetQueryPool`, `vkCmdResetQueryPool`): the two host-reset `timestamp` cases.
- **Smaller.** A secondary buffer that continues a render pass knows its colour attachments from the inheritance
  (`render_pass_continue_no_fb`); an image format combination the device doesn't take has every member zero, and one it takes
  has a `maxResourceSize` of at least 2 GiB (`image_format_properties.1d.linear.a1r5g5b5_unorm_pack16`); a buffer the
  driver has no room for is out of memory, not a failure (`max_concurrent.image_view_2d`).

What is left of the shard, and why:

- `driver_properties.driver_id_match` and `conformance_version`: the layer has no registered `VkDriverId` and has passed no
  conformance run, so it reports id 0 and conformance version 0.0.0.0, as Mesa's panvk does on a GPU it has not passed.
  The CTS accepts only a registered id and a known conformance version, so the two fail until both exist.
- `max_concurrent.image_view_2d` ends in `VK_ERROR_OUT_OF_DEVICE_MEMORY` (a resource error, not a failure): the case makes
  16384 views, and a view takes one of the heap's 4096 texture slots when it is made.
- `compute.pipeline.device_group.dispatch_base` and `device_index` (above), `empty_fs.masked_samples` and
  `renderpasses.dynamic_rendering.primary_cmd_buff.basic.2_cmdbuffers_resuming` (a pipeline with no colour attachment).

### The refusals and wrong results that were left, before and after

One custom shard of the 14 cases the run left to the compiler, the pipelines and the core (`record_many_draws` primary 2 and
secondary 1 and 2, `misc.array_of_structs_interface` and `no_rendering`, `framebuffer_attachment.diff_attachments_2d_32x32_48x48`,
`render_to_image` 3D `r16g16_sint`, `empty_fs.masked_samples`, `2_cmdbuffers_resuming`, `atomic_barrier_sum_small`, the three
`memory.binding.aliasing.suballocated` images and `max_concurrent.image_view_2d`), on the board from main's image at 78fcb981 and
from this change's (its libraries and the CTS program relinked against them), each one boot:

| | pass | fail | resource error | crash |
|---|---:|---:|---:|---:|
| before (78fcb981) | 0 | 13 | 1 | 0 |
| after (at the change's first commit) | 10 | 2 | 2 | 0 |
| after the two fixes below | 13 | 1 | 0 | 0 |

What changed:

- **8-bit vertex attributes.** `record_many_draws` used `R8G8B8A8_UINT`: the vertex formats now include every 8-bit family of one
  to four components as UNORM, SNORM, USCALED, SSCALED, UINT and SINT (the fetch reads the bytes and sign-extends or scales
  them). `_secondary_1` passes; the two cases of the large target (131072 draws) are below.
- **Structures between stages.** `misc.array_of_structs_interface`: a Location variable that is a structure of vectors, or an
  array of them, takes a location for each member, element after element, in the compiler's front end (an Input array of them is
  indexed by a constant).
- **Depth or stencil alone, and no attachment.** A pipeline with no colour format is the core's; the Mali backend makes it for a
  colour target of its own (its blend descriptors write no component of it), and a pass with no colour attachment, or none at
  all, draws into a scratch image of the pass's size that the device keeps. `no_rendering` passes (a pipeline whose fragment
  shader writes a colour no attachment has). loinnir-test's "depth alone" judges every pixel of a depth-only pass read by a later one.
- **Keeping several attachments.** A pass that keeps all of several colour attachments is loaded by one pre-frame shader of that many
  outputs (`diff_attachments_2d_32x32_48x48` passes, attachments of two sizes), and one that keeps both the depth and the stencil
  of an image by one shader of both planes (`2_cmdbuffers_resuming` passes, four colour attachments, depth and stencil). A view of
  one aspect of a depth and stencil image is an attachment of that aspect. Keeping some and clearing the others is refused.
- **3D images as render targets.** A 3D image made `2D_ARRAY_COMPATIBLE` has 2D and 2D array views whose layers are the slices of
  a level; a pass draws into a slice (a slice a surface stride from the one before). `render_to_image.3d.mipmap.r16g16_sint`
  passes; loinnir-test's "integer volume" judges every component of a two-level rg16sint volume drawn a slice at a time.
- **Aliasing images.** Images made alike and bound to the same memory at the same offset share one core image
  (`aliasing.suballocated` 8_33, 33_33, 257_33 pass).
- **Heap slots.** A view takes its texture or storage slot when it is first written to a descriptor, not when it is made, so an
  application makes as many views as it likes (`max_concurrent.image_view_2d`, 16384 views, passes).
- **Driver properties.** The Mali device's name is `VectraOS Mali`; the id is still unregistered.

Two more were fixed after that run, on the board (the shard's other cases unchanged):

- **Workgroup atomics** (`atomic_barrier_sum_small`): an atomic on workgroup memory read 0 and changed nothing a plain load
  reads (loinnir-test's probe: the CTS's shape, 64 invocations, the add's result kept, a plain store before it, no barrier
  between: 0 for every sum and old value, 7 for the plain store and load alone), while the same instructions on a storage
  buffer counted. The workgroup memory was mapped uncached for the GPU, and atomics are done at the L2; it is now mapped
  cacheable for the GPU, as a storage image's is, and the probe counts exactly (it is a check of loinnir-test now).
- **A pass of 131072 draws** (`record_many_draws_primary_2` and `_secondary_2`): the pass took a fatal fault when the tiler heap
  ran out at its 32 chunks, and before that the backend reserved 2 KiB a draw (268 MB) for the pass's block. The heap may now
  grow to 128 chunks (the driver grows it on demand), and a pass of more than 4096 draws guesses 256 bytes a draw and is laid out
  again to the room the recipe names if that is short. Both cases pass. (A 4 MiB geometry buffer in place of 64 KiB made every
  pass draw wrong and was dropped.) The incremental render the fragment queue's out-of-memory handler could do was made after (below): a
  pass that outgrew 128 chunks then still took the fatal fault.

What is left:

- `empty_fs.masked_samples`: still fails. See the next section: the core is not at fault.
- `compute.pipeline.device_group.dispatch_base`: a base workgroup needs the base added to `WorkgroupId` and `GlobalInvocationId`
  (the reference adds a base from a system value in the shader and leaves the job offset registers at zero, which a pipeline made
  with the dispatch-base flag would ask the compiler for); not made.

## Passes past the tiler heap, masked samples, device index (2026-12-02)

- **Incremental render.** The heap's growth was already the driver's (it answers the tiler's out-of-memory event with a chunk
  until the heap's maximum, 128 chunks, or until more than eight passes are in flight). A pass that outgrows that is now rendered
  a part at a time, as the firmware intends: a pass that may outgrow the heap (an upper bound from its primitives and tiles,
  4096 draws or more, or an indirect draw) is a stream on each of two queues, the fragment queue registering a handler for the
  tiler-OOM exception around its wait for the tiling. The handler runs a fragment pass of the pass's own descriptors, hands the
  chunks back with FINISH_FRAGMENT, zeroes the tiler context's polygon-list and completed words, and patches the descriptors'
  frame-shader words so the next run loads from the attachments; it counts its runs in a device word. gpucore(2) and malicore(2)
  have the rest. A pass with a resolve, checksums, views, more than eight layers or a plane it does not keep is not laid out so.
  loinnir-test makes a device whose heap may grow to one chunk and draws 12288 additive draws over 4096 x 1920: the handler ran 3
  times, and all 7864320 pixels are exact, with a colour attachment alone and with a depth attachment kept across the parts
  (the second set of draws is behind the first's depth). A pass's block reserves what a draw of the last big pass took, in place of
  a fixed 256 bytes.
- **Masked samples.** loinnir-test's new cases write each sample of a four-sample image by a draw of its own under a one-sample mask
  and read every sample with a compute shader as a multisampled texture: colour, depth32f, and the CTS's own shape (no colour
  attachment, an empty fragment shader, depth 1 into samples 0 and 2 of a cleared depth, D24S8, D32S8, stencil kept and discarded,
  the CTS's four indexed triangles, an occlusion count) are all exact on the board, and the count is 128. So the Mali backend's
  draw and read are right; the CTS case still fails through the Vulkan layer, whose part (vertex input from a buffer, the
  compute shader's texture2DMS lowering) is not isolated.
- **Device index.** The compiler takes SPIR-V's DeviceGroup capability and the DeviceIndex builtin (0, a group of one):
  `compute.pipeline.device_group.device_index` passes.

A shard of 30 cases on the board (`record_many_draws`, `empty_fs`, `compute.pipeline.device_group` and `shader_object_binary`,
and 14 multisample and depth-stencil resolve cases), from main's image at 54717b34 and from this change:

| | pass | fail | not supported |
|---|---:|---:|---:|
| before | 10 | 3 | 20 |
| after | 11 | 2 | 20 |

The three `record_many_draws` cases pass in both: their 131072 draws now also run with the handler registered. The case that
moved is `device_index`; `dispatch_base` and `masked_samples` fail in both.

## Dispatch from a base, masked samples (2026-12-02, later)

- **`vkCmdDispatchBase`.** The hardware numbers a dispatch's workgroups from zero (the job offset registers stay zero), so a
  compute pipeline made with `VK_PIPELINE_CREATE_DISPATCH_BASE` is lowered with the base added in the shader: `WorkgroupId` and
  `GlobalInvocationId` become Private variables filled at the top of the entry function from a built-in of their own plus
  three words of the root block (`RootBlock.dispatchBaseOffset`), the base times the workgroup's size for the global id
  (vulkanlowering(2)). The root block of such a pipeline is 564 bytes with the base zero for `vkCmdDispatch` and
  `vkCmdDispatchIndirect`, so `indirect_after_base_dispatch` is numbered from zero as it must be; a pipeline made without the flag
  and a base other than 0 fails the command buffer (what Vulkan makes invalid). `NumWorkgroups` is the dispatch's own. A host
  test runs a 2 x 3 x 2 grid from (3, 5, 7) on the Valhall interpreter and checks every invocation's two ids, and that a base of
  zero, or a program made without the flag, is as before. On the board `dispatch_base` passes. `dispatch_base_maintenance5` is not
  supported (`VK_KHR_maintenance5` is not exposed).
- **Robust image access and a multisampled fetch.** A fetch of a 2D multisampled image by a sample, with `robustImageAccess`, was
  refused (`unsupported`); it is now bounded by the image's size and its samples (`OpImageQuerySamples`), and a sample past them
  reads zero (vulkanlowering(2)). vulkan-test's new check runs on a device with and a device without the robust accesses.
- **`empty_fs.masked_samples`.** The case's draw was right all along (the occlusion count was 128, and loinnir-test's copy of its
  shape read every sample exactly). A compute shader that fetches a four-sample texture read the samples wrong when the process had
  written no sampler: of the 64 texels of the 8 x 8 image, one row (the row differing from run to run) had its sample 0 right, and
  every other sample of every texel read zero, from an image a pass drew into and an image cleared whole alike, in colour and in
  depth, with and without robust image access, in D24S8, D32S8 and D32. A plain image's fetch in a compute shader names the heap's
  first sampler (`Heap.samplerBase`, the dummy sampler of the FAU block) in the half of its handle pair that the texture unit
  reads for a multisampled fetch; the core wrote that slot only when a sampler was made (the layer's first `vkCreateSampler` takes
  slot 0), so a process that made none, as the CTS case does, had zero words in it. loinnir-test makes samplers before it fetches
  a sample, which is why the core's own check passed. The heap's copy now writes a nearest sampler to slot 0 if none was ever
  written (gpucore(2)). It was found with vulkan-test's new check, which runs first in the program, before the checks that
  write a sampler: five sample masks on a four-sample depth image drawn as the CTS case draws it (an indexed pie of four
  triangles, no fragment shader, no colour attachment, an occlusion query), on a device with the robust accesses and one without,
  and a reduction of it (an image of one sample and one of four, colour and depth, cleared whole and fetched by constant sample
  index). On the board all of its 10 runs read every texel exactly and the 4 reductions read 256 of 256 samples.
- **A constant sample's offset word.** The compiler gives a fetch of a multisampled texture whose sample is the constant 0 no offset
  word, and one of 1 to 3 a constant word; this was suspected and is not the fault (the case passes with the compiler as it was). A
  host test on the interpreter now reads each of four samples by a constant index, which only a dynamic index had before.

The 47 cases of the compute pipeline group, `empty_fs` and the multisample group that are in the thinned list, on the board, from
main's image at e7c15b39 and from this change's:

| | pass | fail | not supported |
|---|---:|---:|---:|
| before | 21 | 2 | 24 |
| after | 23 | 0 | 24 |

`dispatch_base` and `masked_samples` are the two that moved.

## Venus (2026-11-30)

This run is from before the layer's fixes. With them (brimstone, 2026-11-30, shards of 80) Venus
passed 523, failed 37 and crashed 7, but 35 cases were not begun: four cases the fixes let run
(`memory.requirements` image cases, `memory.allocation` of 4000) are over the runner's 120 s
under TCG, so the images now run batches of 10 in shards of 50; that run is still to make.

On brimstone: arm64 under QEMU's TCG, the layer over the core's Vulkan backend through
Venus, rendered by RADV on the AMD Ryzen 7 9700X's iGPU. 12 boots, four at once, the
longest 252 s; 8.5 minutes in all. The runs were at `vk-cts` aa67d6a1, shards 3 and 4
again at 14135221 (case names over 256 bytes).

### What the failures are

- **Device groups** (12 crashes: `info.physical_device_groups`,
  `info.device_group_peer_memory_features`, `memory.device_group_allocation`): each
  `deqp-vk` faults at address 0 in the device-group queries (Vulkan 1.1), a null pointer
  to find from crashd's backtrace.
- **External memory and fences** (`api.external`, 9 crashes), **image granularity**
  (`api.granularity`, 6 crashes), **tooling info** (2): faults to look into, each with
  crashd's backtrace on the console.
- **Mandatory features and limits** (`info.device_features`,
  `info.device_mandatory_features`, `info.device_properties`, `api.info`): the layer
  reports `robustBufferAccess` off, which Vulkan 1.0 requires; the limits check fails; and
  its Vulkan 1.1, 1.2 and 1.3 property and feature structures disagree with the structures
  they repeat (16-bit storage, 64-bit atomics, maintenance 3).
- **Format features** (`api.format_feature_flags2`, 32 failures): the `FLAGS2` bits
  the layer reports for buffers and linear tiling lack bits the CTS expects.
- **Pipelines the layer refuses** (`memory.pipeline_barrier`, `pipeline.monolithic`,
  `api.command_buffers`): `VK_ERROR_FEATURE_NOT_PRESENT` or `VK_ERROR_UNKNOWN` from
  `vkCreateGraphicsPipelines` or `vkCreateImage`, where a case expected them made.
- **Descriptor pools** (`api.descriptor_pool`, 4): `vkAllocateDescriptorSets` returns
  `VK_ERROR_OUT_OF_POOL_MEMORY` where the cases expect sets.
- **Image results** (`memory.pipeline_barrier` blits and copies, one
  `renderpasses.dynamic_rendering`): wrong pixels.
- **The port's own gaps:** two Amber cases need `.amber` files the image doesn't carry.

### Totals by group

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api | 853 | 284 | 61 | 480 | 7 | 20 | 1 | 0 |
| compute | 111 | 10 | 1 | 98 | 0 | 2 | 0 | 0 |
| info | 19 | 13 | 3 | 1 | 0 | 2 | 0 | 0 |
| memory | 238 | 107 | 22 | 93 | 0 | 10 | 6 | 0 |
| pipeline | 100 | 18 | 11 | 71 | 0 | 0 | 0 | 0 |
| renderpasses | 20 | 1 | 1 | 18 | 0 | 0 | 0 | 0 |
| synchronization | 20 | 16 | 1 | 2 | 0 | 0 | 1 | 0 |
| **all** | 1361 | 449 | 100 | 763 | 7 | 34 | 8 | 0 |

### By group of two names

| group | cases | pass | fail | not supported | quality warning | crash | timeout | missing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| api.buffer | 18 | 15 | 0 | 2 | 0 | 1 | 0 | 0 |
| api.buffer_marker | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.buffer_memory_requirements | 30 | 5 | 0 | 25 | 0 | 0 | 0 | 0 |
| api.buffer_view | 10 | 1 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.command_buffers | 100 | 37 | 4 | 59 | 0 | 0 | 0 | 0 |
| api.copy_and_blit | 40 | 5 | 1 | 34 | 0 | 0 | 0 | 0 |
| api.debug_utils | 3 | 0 | 0 | 3 | 0 | 0 | 0 | 0 |
| api.descriptor_pool | 6 | 2 | 4 | 0 | 0 | 0 | 0 | 0 |
| api.descriptor_set | 6 | 3 | 2 | 1 | 0 | 0 | 0 | 0 |
| api.device_drm_properties | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.device_init | 30 | 17 | 1 | 12 | 0 | 0 | 0 | 0 |
| api.driver_properties | 5 | 1 | 4 | 0 | 0 | 0 | 0 | 0 |
| api.ds_color_copy | 100 | 0 | 0 | 100 | 0 | 0 | 0 | 0 |
| api.extension_duplicates | 4 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.external | 15 | 1 | 0 | 5 | 0 | 9 | 0 | 0 |
| api.fill_and_update_buffer | 15 | 10 | 0 | 5 | 0 | 0 | 0 | 0 |
| api.format_feature_flags2 | 100 | 68 | 32 | 0 | 0 | 0 | 0 | 0 |
| api.fragment_shader_output | 15 | 15 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.frame_boundary | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.get_device_proc_addr | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| api.get_memory_commitment | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.granularity | 25 | 0 | 0 | 19 | 0 | 6 | 0 | 0 |
| api.image_clearing | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| api.image_compression_control | 15 | 0 | 0 | 15 | 0 | 0 | 0 | 0 |
| api.info | 57 | 30 | 8 | 19 | 0 | 0 | 0 | 0 |
| api.invariance | 3 | 0 | 0 | 2 | 0 | 0 | 1 | 0 |
| api.maintenance3_check | 100 | 0 | 0 | 99 | 0 | 1 | 0 | 0 |
| api.maintenance5 | 9 | 0 | 0 | 9 | 0 | 0 | 0 | 0 |
| api.maintenance6_check | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.maintenance7 | 2 | 0 | 0 | 2 | 0 | 0 | 0 | 0 |
| api.null_handle | 24 | 23 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.object_management | 55 | 34 | 2 | 11 | 7 | 1 | 0 | 0 |
| api.performance_counters_by_region | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| api.pipeline | 9 | 6 | 1 | 2 | 0 | 0 | 0 | 0 |
| api.smoke | 6 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| api.tooling_info | 2 | 0 | 0 | 0 | 0 | 2 | 0 | 0 |
| api.version_check | 3 | 1 | 1 | 1 | 0 | 0 | 0 | 0 |
| compute.pipeline | 37 | 10 | 1 | 24 | 0 | 2 | 0 | 0 |
| compute.shader_object_binary | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| compute.shader_object_spirv | 37 | 0 | 0 | 37 | 0 | 0 | 0 | 0 |
| info.build | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_features | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_group_peer_memory_features | 1 | 0 | 0 | 0 | 0 | 1 | 0 | 0 |
| info.device_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_mandatory_features | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_memory_budget | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| info.device_memory_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_no_khx_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.device_properties | 1 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| info.device_queue_family_properties | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extension_device_functions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_extensions | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.instance_layers | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.memory_limits | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.physical_device_groups | 1 | 0 | 0 | 0 | 0 | 1 | 0 | 0 |
| info.physical_devices | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| info.platform | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.address_binding_report | 5 | 0 | 0 | 5 | 0 | 0 | 0 | 0 |
| memory.allocation | 10 | 8 | 0 | 0 | 0 | 0 | 2 | 0 |
| memory.binding | 25 | 7 | 3 | 15 | 0 | 0 | 0 | 0 |
| memory.concurrent_access | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| memory.decompression | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.device_group_allocation | 10 | 0 | 0 | 0 | 0 | 10 | 0 | 0 |
| memory.device_memory_report | 11 | 0 | 0 | 11 | 0 | 0 | 0 | 0 |
| memory.external_memory_acquire_unmodified | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.external_memory_host | 8 | 0 | 0 | 8 | 0 | 0 | 0 | 0 |
| memory.mapping | 10 | 6 | 0 | 4 | 0 | 0 | 0 | 0 |
| memory.pageable_allocation | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| memory.pipeline_barrier | 92 | 74 | 17 | 0 | 0 | 0 | 1 | 0 |
| memory.requirements | 26 | 11 | 2 | 10 | 0 | 0 | 3 | 0 |
| memory.zero_initialize_device_memory | 10 | 0 | 0 | 10 | 0 | 0 | 0 | 0 |
| pipeline.monolithic | 100 | 18 | 11 | 71 | 0 | 0 | 0 | 0 |
| renderpasses.dynamic_rendering | 20 | 1 | 1 | 18 | 0 | 0 | 0 | 0 |
| synchronization.basic | 20 | 16 | 1 | 2 | 0 | 0 | 1 | 0 |
| **all** | 1361 | 449 | 100 | 763 | 7 | 34 | 8 | 0 |

### Cases that did not pass

Failed, errored, crashed or timed out (what the console said, and for a crash or timeout where the process ended):

- `dEQP-VK.api.buffer.basic.size_max_uint64` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.command_buffers.record_many_draws_primary_2` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_1` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.command_buffers.record_many_draws_secondary_2` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.command_buffers.render_pass_continue_no_fb` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.api.copy_and_blit.dedicated_allocation.image_to_image.all_formats.color.2d_to_2d.bc7_unorm_block.r32g32b32a32_uint.general_optimal` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.api.descriptor_pool.repeated_free_reset_long` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_free_reset_short` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_reset_long` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_pool.repeated_reset_short` Fail: vkd.allocateDescriptorSets(device, &descriptorSetInfo, &testSets[0]): VK_ERROR_OUT_OF_POOL_MEMORY at vktApiDescriptorPoolTests.cpp:162
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_binding.layout_binding_order` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/api/descriptor_set/descriptor_set_layout_binding/layout_binding_order.amber' at tcuResource.cpp:51
- `dEQP-VK.api.descriptor_set.descriptor_set_layout_lifetime.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.device_init.create_instance_layer_name_abuse.basic` Fail: Runtime check failed: '!gotInstance' at vktApiDeviceInitializationTests.cpp:568
- `dEQP-VK.api.driver_properties.conformance_version` Fail: Wrong driver conformance version (not known) at vktApiDriverPropertiesTests.cpp:117
- `dEQP-VK.api.driver_properties.driver_id_match` Fail: Driver ID did not match any known driver at vktApiDriverPropertiesTests.cpp:74
- `dEQP-VK.api.driver_properties.info_zero_terminated` Fail: Driver info is not a null-terminated string at vktApiDriverPropertiesTests.cpp:92
- `dEQP-VK.api.driver_properties.name_zero_terminated` Fail: Driver name is not a null-terminated string at vktApiDriverPropertiesTests.cpp:86
- `dEQP-VK.api.external.fence.opaque_fd.dup2_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_fd.reset_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_win32_kmt.signal_wait_import_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.fence.opaque_win32.import_multiple_times_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_fd.dup2_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_fd.signal_export_import_wait_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_win32_kmt.reimport_temporary` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.opaque_win32.signal_export_import_wait_permanent` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.external.semaphore.sync_fd.transference_temporary` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.format_feature_flags2.b10g11r11_ufloat_pack32` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.b8g8r8a8_srgb` Fail: Buffer features: missing flags 0x0000000000000010 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc1_rgb_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000001401 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc1_rgba_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc2_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000001401 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc3_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc4_snorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc5_snorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc6h_sfloat_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc7_srgb_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.bc7_unorm_block` Fail: Linear tiling features: missing flags 0x0000000000004001 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.d32_sfloat` Fail: Linear tiling features: missing flags 0x0000000200004801 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.e5b9g9r9_ufloat_pack32` Fail: Linear tiling features: missing flags 0x0000000000004803 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r16g16b16a16_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32b32a32_sfloat` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r32g32b32a32_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8_snorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8_unorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_snorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8_unorm` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_sint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_srgb` Fail: Buffer features: missing flags 0x0000000000000010 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.format_feature_flags2.r8g8b8a8_uint` Fail: Buffer features: missing flags 0x0000000000000018 at vktApiFormatPropertiesExtendedKHRtests.cpp:55
- `dEQP-VK.api.get_device_proc_addr.non_enabled` Fail: Fail
- `dEQP-VK.api.granularity.in_render_pass.r16g16_sint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.in_render_pass.r8_uint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.multi.r16g16_sint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.multi.r8_uint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.single.r16g16_sint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.granularity.single.r8_uint` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.info.format_properties.a1r5g5b5_unorm_pack16` Fail: optimalTilingFeatures: required: VK_FORMAT_FEATURE_BLIT_DST_BIT|VK_FORMAT_FEATURE_BLIT_SRC_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT|VK_FORMAT_FEATURE_SAMPLED_IMA
- `dEQP-VK.api.info.get_physical_device_properties2.features.16_bit_storage_features` Fail: Mismatch between VkPhysicalDevice16BitStorageFeatures at vkDeviceFeatures2.inl:43
- `dEQP-VK.api.info.vulkan1p2_limits_validation.khr_maintenance_3` Fail: fail
- `dEQP-VK.api.info.vulkan1p2.feature_extensions_consistency` Fail: Mismatch between VkPhysicalDeviceShaderAtomicInt64Features and VkPhysicalDeviceVulkan12Features at vktApiFeatureInfo.cpp:6987
- `dEQP-VK.api.info.vulkan1p2.properties` Fail: VkPhysicalDeviceVulkan11Properties initialization failure
- `dEQP-VK.api.info.vulkan1p2.property_extensions_consistency` Fail: Mismatch between VkPhysicalDeviceMaintenance3Properties and VkPhysicalDeviceVulkan11Properties at vktApiFeatureInfo.cpp:7440
- `dEQP-VK.api.info.vulkan1p3_limits_validation.max_inline_uniform_total_size` Fail: fail
- `dEQP-VK.api.info.vulkan1p3.properties` Fail: VkPhysicalDeviceVulkan13Properties initialization failure
- `dEQP-VK.api.invariance.random` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.api.maintenance3_check.descriptor_set` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.descriptor_set` Fail: Got invalid error code: VK_ERROR_OUT_OF_POOL_MEMORY
- `dEQP-VK.api.object_management.max_concurrent.image_view_2d` ResourceError: vk.createImageView(device, pCreateInfo, pAllocator, &object): VK_ERROR_OUT_OF_DEVICE_MEMORY at vkRefUtilImpl.inl:404
- `dEQP-VK.api.object_management.multithreaded_per_thread_resources.compute_pipeline` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.pipeline.pipeline_invalid_pointers_unused_structs.graphics` Fail: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.api.tooling_info.validate_getter` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.tooling_info.validate_tools_properties` Crash: process ended (252) with the case unfinished
- `dEQP-VK.api.version_check.entry_points` Fail: Fail
- `dEQP-VK.compute.pipeline.basic.atomic_barrier_sum_small` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/compute/atomic_barrier_sum_small.amber' at tcuResource.cpp:51
- `dEQP-VK.compute.pipeline.device_group.device_index` Crash: process ended (252) with the case unfinished
- `dEQP-VK.compute.pipeline.device_group.dispatch_base` Crash: process ended (252) with the case unfinished
- `dEQP-VK.info.device_features` Fail: robustBufferAccess is not supported
- `dEQP-VK.info.device_group_peer_memory_features` Crash: process ended (252) with the case unfinished
- `dEQP-VK.info.device_mandatory_features` Fail: Not all mandatory features are supported, see log and vkspec.html#features-requirements
- `dEQP-VK.info.device_properties` Fail: deviceProperties - feature limits failed
- `dEQP-VK.info.physical_device_groups` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.allocation.basic.size_4KiB.reverse.count_4000` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.allocation.basic.size_64.mixed.count_1000` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.binding.aliasing.suballocated.image_257_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.binding.aliasing.suballocated.image_33_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.binding.aliasing.suballocated.image_8_33` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.memory.device_group_allocation.basic.percent_1.forward.count_12` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_1KiB.mixed.count_100` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_256.mixed.count_10` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_4KiB.reverse.count_4000` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.basic.size_64.mixed.count_1000` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.0` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.27` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.45` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.63` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.device_group_allocation.random.81` Crash: process ended (252) with the case unfinished
- `dEQP-VK.memory.pipeline_barrier.all_device.1024_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.1048576_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_2` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.65536_vertex_buffer_stride_4` Fail: 3:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.all_device.8192_vertex_buffer_stride_4` Fail: 12:ImageCopyToImage Image comparison failed
- `dEQP-VK.memory.pipeline_barrier.all.8192_vertex_buffer_stride_4` Fail: 2:ImageBlitToImage Image comparison failed
- `dEQP-VK.memory.pipeline_barrier.host_write_uniform_buffer.1048576` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.65536_vertex_buffer_stride_2` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.65536_vertex_buffer_stride_4` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.host_write_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 9:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1024_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.1048576_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.65536_vertex_buffer_stride_2` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.65536_vertex_buffer_stride_4` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_dst_vertex_buffer.8192_vertex_buffer_stride_4` Fail: 6:SubmitCommandBuffer failed to prepare, got exception: vk.createGraphicsPipelines(device, pipelineCache, 1u, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtil.cpp:36
- `dEQP-VK.memory.pipeline_barrier.transfer_src_transfer_dst.8192` Fail: 3:ImageBlitToImage Image comparison failed
- `dEQP-VK.memory.requirements.core.image.regular_tiling_optimal` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.requirements.dedicated_allocation.buffer.regular` Fail: Runtime check failed: 'validValueVkBool32(m_allUsageFlagsPrefersDedicatedAllocation)' at vktMemoryRequirementsTests.cpp:618
- `dEQP-VK.memory.requirements.dedicated_allocation.buffer.sparse_residency` Fail: Runtime check failed: 'validValueVkBool32(m_allUsageFlagsPrefersDedicatedAllocation)' at vktMemoryRequirementsTests.cpp:618
- `dEQP-VK.memory.requirements.dedicated_allocation.image.regular_tiling_optimal` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.memory.requirements.extended.image.regular_tiling_optimal` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.pipeline.monolithic.depth.nocolor.format.d32_sfloat.compare_ops.point_list_always_never_equal_less_depth_bounds_test` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.early_destroy.no_cache` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.empty_fs.masked_samples` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.empty_fs.vert_no_fs` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:390
- `dEQP-VK.pipeline.monolithic.extended_dynamic_state.before_good_static.stencil_state_extra_pipeline_face_both_dual_lt_dec_wrap_clear_1_ref_0_pass` Fail: retcode: VK_ERROR_FEATURE_NOT_PRESENT at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.framebuffer_attachment.diff_attachments_2d_32x32_48x48` Fail: vk.endCommandBuffer(commandBuffer): VK_ERROR_UNKNOWN at vkCmdUtil.cpp:74
- `dEQP-VK.pipeline.monolithic.input_assembly.primitive_restart.index_type_uint16.restart_disabled_triangle_list` ResourceError: Failed to open file: '/lib/vk-cts/vulkan/amber/pipeline/input_assembly/primitive_restart/restart_disabled_triangle_list_uint16.amber' at tcuResource.cpp:51
- `dEQP-VK.pipeline.monolithic.max_varyings.test_fragment_io_between_geometry_fragment` Fail: retcode: VK_ERROR_UNKNOWN at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.misc.no_rendering` Fail: retcode: VK_ERROR_INITIALIZATION_FAILED at vkPipelineConstructionUtil.cpp:176
- `dEQP-VK.pipeline.monolithic.no_position.explicit_declarations.basic.multiview.v0` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_UNKNOWN at vkRefUtilImpl.inl:390
- `dEQP-VK.pipeline.monolithic.render_to_image.dedicated_allocation.3d.mipmap.r16g16_sint` Fail: vk.createImage(device, pCreateInfo, pAllocator, &object): VK_ERROR_FEATURE_NOT_PRESENT at vkRefUtilImpl.inl:390
- `dEQP-VK.renderpasses.dynamic_rendering.primary_cmd_buff.basic.2_cmdbuffers_resuming` Fail: Rendered color image is not correct at vktDynamicRenderingTests.cpp:1205
- `dEQP-VK.synchronization.basic.binary_semaphore.chain` Timeout: process ended (killed) with the case unfinished
- `dEQP-VK.synchronization.basic.fence.multi_waitall_false` Fail: vk.queueSubmit(queue, 1u, &submitInfo, fence[SECOND_FENCE]): VK_ERROR_UNKNOWN at vktSynchronizationBasicFenceTests.cpp:320

### Quality warnings

- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.compute_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail_multiple.graphics_pipeline`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.buffer_storage_large`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.descriptor_pool`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.fence_signaled`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.image_view_2d_arr`: Allocation callbacks not called
- `dEQP-VK.api.object_management.alloc_callback_fail.pipeline_cache`: Allocation callbacks not called
