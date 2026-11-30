# ports/vk-cts: the Vulkan CTS for VectraOS

The Khronos Vulkan conformance test suite (VK-GL-CTS, Apache-2.0), ported as a tier 1 C++ program, `deqp-vk`, to run
against our Vulkan layer (graphics/vulkan/drivers/core) as a **report** (D174 section 4: conformance is a report, not a
claim; D205). It runs on the Orange Pi 6 Plus's Mali, the real report (`docs/boards/orangepi-6-plus/cts.md`), and the
same cases run under Venus in QEMU, which checks the layer without the board. No test judges what it finds.
Its files are not in this tree: the pinned release is fetched into `.cache/ports/vk-cts` and our patches, kept here as
a series, are applied to it there, as vkmark's are (ports/vkmark).

```sh
ports/vk-cts/fetch.sh            # vulkan-cts-1.4.5.5 (15236af1b84662bbf9a88c6a44e7b064c3da290e) and its pinned dependencies
ports/vk-cts/apply-patches.sh    # patches/*.patch onto the CTS with git am (--reset to start over)
ports/vk-cts/programs.sh         # the cases' SPIR-V, made here by the CTS's vk-build-programs (host cmake, ninja, python3)
```

With the patched source present, tier 1's build (cmake/Tier1.cmake) includes `cmake/VkCts.cmake`, which compiles the
sources of `sources.txt` with the tier 1 clang++ into `bin/deqp-vk`, with `compat/` (what the libc lacks), linked against
FDIO, the Vulkan layer's registry and the shared Swift runtime, and `run.c` into `bin/vkcts-run`. vk-cts(8) is the page.

## What is run

The subset: `dEQP-VK.info`, `api`, `memory`, `compute`, `pipeline.monolithic`, `renderpasses.dynamic_rendering` and
`synchronization.basic`; not WSI, video, ray tracing or mesh shading. The CTS's mustpass lists for them are 330,000 cases
for `api` alone, which a boot of five minutes cannot run in tens of thousands of boots, so `cases.sh` makes the report's
list from them: at most 5 cases of each group of three names, at most 100 of each group of two, evenly spaced, in
shards of 120 cases (1361 cases in 12 shards). Growing the subset is raising those numbers and adding groups, in
`cases.sh` and in the package's list (patch 0001).

`board-shards.sh` does the same on the board, a boot of `esp-board-vkcts` for each shard through the board-run skill's script.
`shards.sh` makes an image for each shard (`vx mkbootfs`) and boots each under QEMU with Venus, a console log for each;
`report.sh` turns the logs into the report.

## The series

| Patch | What |
|---|---|
| 0001 | Only the subset's groups are in the test package and the build |
| 0002 | `qpReleaseInfo.inl` written by hand: `gen_release_info.py` needs Python |
| 0003 | No glslang or SPIRV-Tools on the device: `vkNoShaderTools.cpp` says NotSupported where `vkShaderToSpirV.cpp` and `vkSpirVAsm.cpp` compile and assemble; the shaders are the SPIR-V `programs.sh` made |
| 0004 | A platform for VectraOS (`tcuVectraosPlatform.cpp`): no window system; Vulkan is the layer's `vkGetInstanceProcAddr`, linked in |
| 0005 | `--deqp-log-filename=-` drops the XML log: nothing under the program to write one to, and the console carries each case's result |
| 0006 | No `std::random_device`: a fixed seed in the three places that use one |
| 0007 | `-DDEQP_DISABLE_VK_VIDEO_TESTS` also skips the video libraries on Unix (the host build turns it on) |
| 0008 | A run the CTS ended early (a fatal error such as running out of memory ends the process before its other cases) exits 3, not 1, so the runner runs the cases it never began |

To change a patch: commit in `.cache/ports/vk-cts` (amend, or reset to `vectraos-base` and re-apply), then write the
series again with
`git -C .cache/ports/vk-cts format-patch --keep-subject -o ports/vk-cts/patches vectraos-base`, and review its diff.

## Its dependencies, and how each is carried

- **The release.** `vulkan-cts-1.4.5.5`: its generated Vulkan headers are `VK_HEADER_VERSION` 341, those of
  `data/vulkan/vk.xml` that the layer's `td_vulkan.h` is generated from, which no other release has (1.4.5.0 has 335,
  1.4.6.0 has 348). The layer implements Vulkan 1.3; the CTS asks what the device supports and runs those cases.
- **SPIRV-Tools, glslang, SPIRV-Headers, Amber, jsoncpp** at the commits the release's `external/fetch_sources.py`
  names (that script is Python; `fetch.sh` carries them in bash). glslang and SPIRV-Tools are host tools only, to make
  SPIR-V (D4, D55): `programs.sh` builds the CTS's `vk-build-programs` with them. Amber is compiled into `deqp-vk`
  (the pipeline tests use it); its two generated Vulkan wrapper files are made by its own CMake, with Python, on the
  host (`programs.sh` keeps them in `.cache/ports/vk-cts-generated`). zlib and libpng are the CTS's fallbacks for a
  host without them, and are used by nothing on the device.
- **sources.txt** is the list of the sources the CTS's own build compiles for the subset's package (from
  `ninja -t commands vk-build-programs` of the host build), less the shader tools and plus the platform's.
- **compat/** is what the libc lacks (signals, sockets, fenv, semaphores, the hyperbolic functions...): headers that say
  what the CTS's delibs compile against, and `compat.c`, which fails the calls that mean nothing here and writes the
  arithmetic from the libc's. The libc itself is unchanged.

## Sizes

Said in vk-cts(8) and `docs/boards/orangepi-6-plus/cts.md` where they were measured.
