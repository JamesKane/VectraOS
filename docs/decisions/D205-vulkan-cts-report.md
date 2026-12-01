# D205. The Khronos Vulkan CTS is a tier 1 port, run as a report on a thinned subset of its mustpass lists: vulkan-cts-1.4.5.5 (the release with our headers' version), SPIR-V made on the host by the CTS's own `vk-build-programs`, a runner that restarts it after a crash, and a report that counts each group (proposed, 2026-11-30; carries out D174 section 4 and order step 7)

Status: proposed.

D174 §4 says "conformance is a report, not a claim", and its order ends with "the
Khronos CTS (VK-GL-CTS) built as a tier 1 port, run as a report". The owner chose
(2026-11-30) a subset to start, `dEQP-VK.api`, `memory`, `compute`,
`pipeline.monolithic`, `dynamic_rendering` and `synchronization.basic`, to grow once those are
clean; the Orange Pi's Mali is the real report, and the same list runs under Venus
in QEMU on brimstone, which checks the layer without the board. This record is how.

## The decision

1. **The release is `vulkan-cts-1.4.5.5`** (commit 15236af1b84662bbf9a88c6a44e7b064c3da290e).
   Its generated Vulkan files are `VK_HEADER_VERSION` 341, the version of
   `data/vulkan/vk.xml` our `td_vulkan.h` is made from; 1.4.5.0 is 335, 1.4.6.0 348,
   1.4.7.1 (the latest) 364. The CTS has its own copies of the headers, so the match is
   about the extensions and features it knows, not about compiling. The layer implements
   1.3: the CTS asks the device what it supports and the cases it can't run say not
   supported. Every dependency is pinned at the commit that release's
   `external/fetch_sources.py` names (SPIRV-Tools, glslang, SPIRV-Headers, Amber, jsoncpp; zlib
   and libpng by checksum, as the CTS's fallbacks for a host build). That script is Python;
   `ports/vk-cts/fetch.sh` does it in bash. Vulkan-Docs, the validation layers and the
   video samples aren't fetched: the subset needs none (the generated `.inl` files are in
   the CTS).
2. **The shaders are SPIR-V made on the host** (D55, D4), with the CTS's own tool:
   `vk-build-programs`, built on the host (cmake, ninja, a C++ compiler; python3 for
   Amber's two generated wrapper headers) with glslang and SPIRV-Tools, runs the
   report's cases' shader programs and writes each one's SPIR-V and an index
   (`--deqp-archive-dir`'s `vulkan/prebuilt`). `deqp-vk` on the device has neither
   glslang nor SPIRV-Tools: patch 0003 replaces the compiler's, assembler's and
   validator's files with ones that say NotSupported, and a case that needs a compile
   at run time says so. For a subset the list of 1361 cases makes 327 files and 1.4 MB;
   the CTS's whole subset's programs would be 25000 files and 260 MB, with an index of 70 MB, which
   is why the programs are made for the cases that run (`-n` with the list), not for the
   package.
3. **The subset is thinned.** The mustpass lists for it are 330 thousand cases in `api`, 290
   thousand in `pipeline.monolithic`, 60 thousand in `compute` and 27 thousand in dynamic
   rendering. At a few cases a second no boot of five minutes runs more than a few
   hundred, and a report of tens of thousands of boots is not one anyone reads. So
   `cases.sh` takes at most 5 of each group of three names and 100 of each group of two,
   evenly spaced in the mustpass's order: 1361 cases from every corner of the subset.
   The same rule on the same lists is the same list; growing the subset is raising the numbers
   and adding groups. The report says what it ran, not what the mustpass has.
4. **The package is cut to the subset** (patch 0001: the test package registers only
   the groups, the CMake builds only their libraries). The program is `bin/deqp-vk`, of
   20 MB unstripped, with its data (the SPIR-V, 1.4 MB) in bootfs's `lib/vk-cts`.
   Sources are compiled by `cmake/VkCts.cmake` from `ports/vk-cts/sources.txt` (what
   the CTS's build compiles for the package, written from it), as vkmark's are.
5. **The platform is ours** (patch 0004): a `tcu::Platform` with no window system whose
   Vulkan library is `vkGetInstanceProcAddr`, linked against the layer's registry as
   vkmark is. What the libc lacks is `ports/vk-cts/compat/`: headers for what the CTS's
   delibs compile against (signals, sockets, semaphores, fenv, math) and a C file of
   stubs that fail and arithmetic over the libc's exp and log. The libc is unchanged; where
   it should grow, that is for its own milestone.
6. **The runner** `vkcts-run` (C: it only starts processes, spawn(2)) runs a shard's list
   10 cases to a `deqp-vk` (25 at first: a case over the batch's limit cost the rerun of all
   the others); a batch that ends other than with the CTS's 0 or 1 (3, a run the CTS
   ended early after a fatal error such as running out of memory, patch 0008; a fault, which
   the runner releases from crashd at once rather than after its 30 s hold; or over 120 s:
   killed through `/proc/<pid>/ctl`) is run again a case to a process under
   30 s, so the case with no result is the one that crashed. The CTS prints each case's
   result on the console, `--deqp-log-filename=-` (patch 0005) drops the XML log (nothing
   under the program to write it to), and the runner's own `vkcts:` lines mark each process's
   end. No signals, no `fork`: those are why a batch's progress isn't known to the runner and the
   rerun is the way.
7. **A shard is a boot**, within the five minutes of D88: `shards.sh` makes an image for
   each of the 28 shards of up to 50 cases (12 of 120 at first; once the layer's fixes let the slow
   `memory.requirements` and `memory.allocation` cases run, over 120 s each under Venus, a shard with one
   such case could pass its five minutes), dealt to them in turn so a family
   of slow cases spreads over all of them (the list is `lib/vk-cts/shard`, a bootfs file, which
   `vx mkbootfs` writes anew; the cmdline reaches only the launcher), boots it under QEMU with
   Venus, and keeps the console. `report.sh` turns the consoles into counts for each group (pass,
   fail, not supported, quality warning, crash, timeout, and missing for a case no console
   began) and the names of the cases that did not pass.
8. **It is a report, never a gate.** Nothing in `vx test`'s suites judges a case's result.
   `boot-vkcts` runs the smoke cases (`dEQP-VK.info`, `dEQP-VK.api.smoke`) and judges
   only that the runner started and ended; it is mapped to `ports/vk-cts/` in
   `docs/risk.tsv`, so only a change to the port runs it. The numbers live in
   `docs/boards/orangepi-6-plus/cts.md`, a Venus section and the board's, which the owner
   runs.

## Not chosen

- **glslang and SPIRV-Tools on the device** (the CTS's default): a compiler and a validator of
  three hundred files on the device against D55, and a run that compiles shaders is slower and
  tests the compiler as much as the layer.
- **The full mustpass**: days of boots, for a report no one can read.
- **Python in the tree** for `fetch_sources.py` and `gen_framework.py`: the CTS's generated files are
  in the release; the one script run (`gen_release_info.py`) is replaced by a written file (patch 0002).
- **A process per case**: the CTS builds its whole test tree each time it starts. Batches
  are the speed; a process per case is the way back from a crash.

## The first report (2026-11-30, under Venus)

On brimstone, arm64 under TCG with Venus on its AMD iGPU, the 1361 cases ran in 12 boots,
four at once, the longest 252 s, 8.5 minutes in all: 449 passed, 100 failed, 763 not
supported, 7 quality warnings, 34 crashed and 8 timed out; every case has a result. The
numbers and the cases are in `docs/boards/orangepi-6-plus/cts.md`. The console cuts a line
longer than about 200 characters in two, which the report joins.

## Open

- Shard numbers and thinning are the first guess; they are in `cases.sh`.
- The board's run (2026-11-30): 383 passed, 150 failed, 791 not supported, 30 crashed, in 12 boots
  of 90 to 142 s, the runner pausing after each process (`-w`) so the 115200-baud console drops
  no debuglog record (without it 40% of a shard was lost). After the layer's fixes of that report
  (2026-12-01): 477 passed, 66 failed, 803 not supported, 8 crashed; the board's shards are of 120
  (`board-shards.sh -n`), as it runs natively what is slow under TCG.
- The images carry the Amber scripts of the subset's groups.
- A timeout under TCG may be the emulator's speed, not a hang; the board's run tells.
