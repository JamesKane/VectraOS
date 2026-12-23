# Programs with no Athanor build

What Croi's CMake built (`CMakeLists.txt` and `kernel/CMakeLists.txt`, last at commit 8e587ef6, and `cmake/Tier1.cmake`) and no Athanor image
has: how each was built, and what tested it. Their sources are in the tree. Nothing compiles most of them now, so expect calls of Croi's. At the
end, the images and the checks that went.

- **To port one:** build it with `croi_user_program(OUT ...)` as below, in `kernel-athanor/devices.cmake` for a driver (its `driver.manifest`
  goes into `_records`) or in the CMake file of the boot that tests it. Then take its row out of here.
- **Modules:** a program names none: `cmake/CroiUser.cmake` finds what it imports. A library directory that is a module there (`drivers/block/lib`,
  as `Sd`) is imported; one that isn't (`drivers/video/lib`) is compiled in, as the sources below say.
- **REPORT** is `user/test/native/Check.swift user/test/report/Report.swift`, the native tests' report.
- **UNMARKED** may be needed: Croi's build didn't take the mark.
- **Gone:** Croi's own tests that Athanor's suites replace (sys-test, ipc-test, node-test, pci-test, acpi-test, warmboot-test), and m2, whose
  budgets nothing judges now (`docs/performance.md`, "Kernel and IPC").
- **Left out:** icount, which waits for the speed pass (`user/icount`; its image is below).

## Run in QEMU

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| send | `PIE SYS IPC SWIFT services/fs/send/Main.swift` | no boot ran it; the host's FsTests judge the stream it copies |
| display-test | `PIE SYS IPC SWIFT drivers/display/tests/native/Main.swift REPORT` | `drivers/display/tests/native/display-test.manifest`, in the desktop's image |
| video-soft | `PIE SYS IPC SWIFT drivers/video/soft/Main.swift drivers/video/lib/*.swift` | `drivers/video/soft/video-soft.manifest`; video-test |
| video-test | `PIE SYS IPC SWIFT drivers/video/soft/tests/native/Main.swift drivers/video/lib/*.swift REPORT` | `drivers/video/soft/tests/native/video-test.manifest` |
| tls-test | `PIE SYS IPC SWIFT system/tls/tests/native/Main.swift REPORT` | `system/tls/tests/native/tls-test.manifest`, `lib/tls/roots.pem` and `other-root.pem` from `system/tls/tests/pki`; `system/tls/tests/boot-tls.sh` starts openssl on the host |
| sdk-test | `PIE SYS IPC SWIFT sdk/tests/native/Main.swift` | `sdk/tests/native/sdk-test.manifest`, minimal beside it, in the desktop's image |
| compose-cpu | `PIE SYS IPC SWIFT services/radharc/tests/cpu/Main.swift REPORT` | `services/radharc/tests/cpu/compose-cpu.manifest`, in terminal-test's image; a budget |
| fat-test | `PIE SYS IPC SWIFT services/fatfs/tests/native/Main.swift REPORT` | `services/fatfs/tests/native/fat-test.manifest`; compare with `check-fat.sh` before porting |
| disk-test | `PIE SYS IPC SWIFT drivers/block/disk/tests/native/Main.swift drivers/block/disk/lib/DiskTool.swift REPORT` | `drivers/block/disk/tests/native/disk-test.manifest`; compare with `check-disk.sh` before porting |
| install-check | `PIE SYS IPC SWIFT system/install/tests/native/Main.swift REPORT` | `system/install/tests/native/install-check.manifest`; compare with `check-install.sh` before porting |
| launch-service | `PIE SYS SWIFT system/launch/tests/native/Service.swift system/launch/tests/TreeService.swift` | launch-test's services a and b (`system/launch/tests/native/manifests`) |
| irq-test | `PIE SYS SWIFT drivers/bus/acpi/tests/native/irq/Main.swift drivers/bus/acpi/tests/native/Firmware.swift` | no manifest; needs an interrupt made on demand (edu's INTx, or a spare PL011 in loopback); compare with hwprobe |
| launch-test (Croi's) | `PIE SYS IPC SWIFT system/launch/tests/native/Main.swift` and the `Apps.swift` of 8e587ef6 | `system/launch/tests/native/manifests/launch-test.manifest.in`; not today's bin/launch-test (`Apps.swift`, `AppsTest.swift`). It asks about the whole system. Two things a search finds in no test of Athanor's: keys written to `/dev/kbin`, and a mapped file's pages evicted and read again. Nor are its budgets measured: files, page cache (D131), ciphers, `services.rss`, and `desktop.rss` as desktop-memory(8). Compare check by check before it goes |
| desktop-test (Croi's) | `PIE SYS IPC SWIFT services/radharc/tests/native/Main.swift` | today's bin/desktop-test (`kernel-athanor/user/programs/desktop-test`) makes most of its checks. Not found there: factotum asking the prompt for a pass session, and the password given only on a yes. Port those before it goes |

## Through the terminal, over a cpu session

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| libhot10k.so | croi_user_library `SYS IPC ONONE SWIFT sdk/examples/minimal/hot/Frame.swift` and 10,000 generated lines, DEFINES HOT_10K: for i from 1 to 555, `struct Item<i>` (a String, an Int and a Double, a method that adds two counts), `enum Kind<i>` of three cases, and a function that switches over it, eighteen lines a time | `sdk/tests/hot/boot-reload.sh`, the time of a reload, for the speed pass; hot reload itself is in the launch boot |

## The GPU (Venus in QEMU on a Linux host, Mali on the Sky1)

loinnir-test, compose-test and mali are built, and the board's images with Mali's firmware (`kernel-athanor/gpu.cmake`). compose-test's
`desktop` mode, started from a cpu session (`services/radharc/tests/gpu/compose-test-desktop.manifest`), is in no image.

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| gpu-test | `PIE SYS IPC SWIFT drivers/gpu/tests/native/*.swift drivers/gpu/tests/native/generated/*.swift REPORT graphics/mali/lib/*.swift graphics/compiler/spirv/*.swift graphics/compiler/ir/*.swift graphics/compiler/passes/*.swift graphics/compiler/valhall/*.swift graphics/compiler/valhall/backend/lib/*.swift STACK 1048576` | the board's: `drivers/gpu/tests/native/gpu-test.manifest`; STACK 1048576 |

## The Sky1 (Orange Pi 6 Plus)

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| board-test | `PIE SYS IPC SWIFT services/board-test/Main.swift REPORT` | `services/board-test/board-test.manifest` |
| twenty | `PIE SYS IPC SWIFT shell/layouts/tests/board/Main.swift` | `shell/layouts/tests/board/twenty.manifest`, drive(1)'s modeswitch |
| crash-test | `PIE SYS IPC SWIFT services/fs/crash-test/Main.swift services/fs/crash-test/lib/CrashPlan.swift` | crash-test(8), by hand from a cpu session, the power cut between its two runs; it writes to `/data`. Not the service crash-test of the crash boot, which is rc's script |
| cdns-gpio | `PIE SYS IPC SWIFT drivers/gpio/cdns-gpio/Main.swift drivers/gpio/cdns-gpio/lib/CdnsGpio.swift` | its `driver.manifest` |
| cdns-i2c | `PIE SYS IPC SWIFT drivers/i2c/cdns-i2c/Main.swift drivers/i2c/cdns-i2c/lib/CdnsI2C.swift` | its `driver.manifest` |
| cdns-spi | `PIE SYS IPC SWIFT drivers/spi/cdns-spi/Main.swift drivers/spi/cdns-spi/lib/CdnsSPI.swift` | its `driver.manifest` |
| rx8900 | `PIE SYS IPC SWIFT drivers/rtc/rx8900/Main.swift drivers/rtc/rx8900/lib/RX8900.swift` | on an I2C bus |
| rts5453 | `PIE SYS IPC SWIFT drivers/typec/rts5453/Main.swift drivers/typec/rts5453/lib/RTS5453.swift` | on an I2C bus |
| vpu | `PIE SYS IPC SWIFT drivers/video/vpu/*.swift drivers/video/vpu/lib/*.swift drivers/video/lib/*.swift` | firmware from `firmware/packages` |
| vpu-test | `PIE SYS IPC SWIFT drivers/video/vpu/native/Main.swift drivers/video/lib/*.swift drivers/video/h264/*.swift drivers/video/hevc/*.swift drivers/video/stream/*.swift drivers/video/vp9/*.swift REPORT` | `drivers/video/vpu/native/vpu-test.manifest`, `lib/video/vp9-lossless.ivf` from the same directory |
| zhouyi | `PIE SYS IPC SWIFT drivers/accel/zhouyi/*.swift drivers/accel/zhouyi/release/Verbs.swift drivers/accel/zhouyi/lib/*.swift drivers/accel/lib/*.swift` | a debug build has `debug/Verbs.swift` and `debug/Probes.swift` in place of `release/Verbs.swift`; firmware from `firmware/packages` |
| npu-test | `PIE SYS IPC SWIFT drivers/accel/tests/native/Main.swift drivers/accel/lib/*.swift REPORT` | `drivers/accel/tests/native/npu-test.manifest` |

## The K1 (Orange Pi RV2), rv64

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| dt-test | `PIE SYS IPC SWIFT drivers/bus/dt/tests/native/Main.swift REPORT` | `drivers/bus/dt/tests/native/dt-test.manifest`; QEMU's rv64 machine without ACPI |
| k1-syscon | `PIE SYS IPC SWIFT drivers/clock/k1-syscon/Main.swift drivers/clock/k1-syscon/lib/*.swift` | its `driver.manifest` |
| k1-pinctrl | `PIE SYS IPC SWIFT drivers/pinctrl/k1-pinctrl/Main.swift drivers/pinctrl/k1-pinctrl/lib/K1Pinctrl.swift` | its `driver.manifest` |
| k1-gpio | `PIE SYS IPC SWIFT drivers/gpio/k1-gpio/Main.swift drivers/gpio/k1-gpio/lib/K1Gpio.swift` | its `driver.manifest` |
| k1-pcie | `PIE SYS IPC SWIFT drivers/bus/k1-pcie/Main.swift drivers/bus/k1-pcie/lib/K1Pcie.swift` | its `driver.manifest` |
| k1-pcie-phy | `PIE SYS IPC SWIFT drivers/phy/k1-pcie-phy/Main.swift drivers/phy/k1-pcie-phy/lib/K1PciePhy.swift` | its `driver.manifest` |
| k1-usb2-phy | `PIE SYS IPC SWIFT drivers/phy/k1-usb2-phy/Main.swift drivers/phy/k1-usb2-phy/lib/K1Usb2Phy.swift` | its `driver.manifest` |
| k1-i2c | `PIE SYS IPC SWIFT drivers/i2c/k1-i2c/Main.swift drivers/i2c/k1-i2c/lib/K1I2C.swift` | its `driver.manifest` |
| k1-tsensor | `PIE SYS IPC SWIFT drivers/thermal/k1-tsensor/Main.swift drivers/thermal/k1-tsensor/lib/K1Tsensor.swift` | its `driver.manifest` |
| k1-emac | `PIE SYS IPC SWIFT drivers/net/k1-emac/Main.swift drivers/net/k1-emac/lib/*.swift` | its `driver.manifest` |
| p1 | `PIE SYS IPC SWIFT drivers/power/p1/Main.swift drivers/power/p1/lib/P1.swift` | on an I2C bus |
| regulator-fixed | `PIE SYS IPC SWIFT drivers/power/regulator-fixed/Main.swift drivers/power/regulator-fixed/lib/FixedRegulator.swift` | its `driver.manifest` |

## Tier 1 (the `*-vectraos` toolchain)

Their recipes stay in the tree. `kernel-athanor/tier1.cmake` includes them in a build that asks (`-DATHANOR_TIER1=ON`): the sysroot, libc++, the
Swift runtime, the libraries gl-test needs, gl-test, swift-hello and swift-async are built and booted there. The rest hasn't been tried.

| Program | Recipe | Test, manifest, machine |
|---|---|---|
| node-test-t1, fdio-test (tier 0's runs in a boot), foundation-test, swift-start, floor-hello, cxx-hello | `cmake/Tier1.cmake`: `system/node/tests/native/Main.swift`, `system/fdio/tests/native/Main.swift`, `user/tier1/{Foundation,Start}.swift`, `floor-hello.c`, `cxx-hello.cpp` | no manifest; each exits 0 if its checks held |
| devloop-t1 | `cmake/Tier1.cmake`: `croi_tier1_dynamic` over `sdk/tests/install/Tier1.swift`, in two versions | `vx install` puts it on a node's volume |
| vulkan-test, vulkan-present | `cmake/Tier1.cmake`: `croi_tier1_c` over `user/tier1/NAME.c` and the shared Vulkan and GLES libraries | `user/tier1/NAME.manifest`, on the board `NAME-board.manifest` |
| kit-gpu-test | `cmake/Tier1.cmake`: `croi_tier1_dynamic` over `ui/kit/tests/native-gpu/Main.swift` REPORT and KitGPU | `ui/kit/tests/native-gpu/kit-gpu-test.manifest` |
| peer-bench, hello-linked, hello-static | `cmake/Tier1.cmake`: `tools/peer-bench/rows.c`, `hello.c` | `tools/peer-bench/peer-bench.manifest`; its budgets, on the board |
| glmark2-es2-vectraos | `cmake/Glmark2.cmake`, `ports/glmark2` | `ports/glmark2/glmark2.manifest` |
| vkmark | `cmake/Vkmark.cmake`, `ports/vkmark` | `ports/vkmark/vkmark.manifest` |
| deqp-vk, vkcts-run | `cmake/VkCts.cmake`, `ports/vk-cts` | `ports/vk-cts/vkcts.manifest`, `lib/vk-cts/shard`; `ports/vk-cts/shards.sh` |

## What goes with them

- **Venus in QEMU:** `-device virtio-gpu-gl-pci,iommu_platform=on,disable-legacy=on,blob=on,venus=on,hostmem=1G -display egl-headless`, and the
  machine's memory a shared `memory-backend-memfd` of its size. `VK_DRIVER_FILES` names the host's driver: a host
  whose display GPU is one of them must keep Venus off it. brimstone's RTX 5070 Ti drives its desktop, whose display probes again every two
  minutes, and a QEMU started on it then printed nothing in 230 s and outlived its kill; the AMD iGPU's driver (`radeon_icd`) works.
- **Firmware:** the packages of `firmware/packages/*.pkg` whose `arch` is the image's, from `.cache/firmware` (`vx firmware fetch`), at
  `lib/firmware/PATH`: a file whose SHA-256 isn't its record's stops the configure, one that isn't cached is left out, a `.cix` is the host's.
- **A devicetree board's trees:** `vx dtc firmware/dts/PATH -I firmware/dts/include --cc CLANG -o dtb/VENDOR/BOARD.dtb` into the ESP, for each
  platform of `docs/hardware/support.tsv` that names one.

## The images that went with Croi's build

Athanor has none of these yet. Each was the launcher's image with `launcher.until=PROGRAM` (the boot ends as PROGRAM does) and, on the board,
`userboot.shutdown=reboot` (back into its own OS). The board's images held every service and driver, the firmware, fs on the NVMe disk
(`services/fs/fs-nvme.manifest`), and no test program but the one named.

| Image | Ran until | Held besides |
|---|---|---|
| board | board-test | board-test, compose-test after loinnir-test, the GPU's, NPU's and VPU's tests |
| board-wedge | never | bin/wedge; `croi.watchdog_limit=150` had the hardware's watchdog end it |
| board-cpu, board-cpu-panic | stayed up | a cpu server for this terminal, swarm, minimal-hot, peer-bench, launch-test (`launch-test page-cache`: D131's budgets); -panic warm-booted into the next kernel on a panic |
| board-desktop | stayed up | board-cpu's and `vx boot`'s desktop; minimal, compose-cpu and twenty for drive(1)'s budgets; crash-test, compose-test, vulkan-present, glmark2, vkmark |
| board-idle | desktop-memory | board-desktop's, and launch-test as desktop-memory: `desktop.rss`, read 45 s in |
| board-install | install | the drivers, console, keyboard and mouse; no service that holds a disk's partition open (fs) or needs the network; board-desktop in `lib/install` |
| board-glmark2, board-glmark2-window | glmark2-offscreen, glmark2-window | `ports/glmark2/glmark2-{offscreen,window}.manifest`, the second with Radharc |
| board-vkmark, -window, -two | vkmark-offscreen, vkmark-window | `ports/vkmark/vkmark-{offscreen,window,second}.manifest`, the last two with Radharc |
| board-vkcts | vkcts | the cases' SPIR-V; `ports/vk-cts/board-shards.sh` made each shard's image from the entries in `build/arm64/vkcts-board-entries`, one `path=file` a line |
| board-kit-gpu | kit-gpu-test | Radharc |
| vkcts-test (QEMU) | vkcts | as board-vkcts; `ports/vk-cts/shards.sh` read `vkcts-entries` and `vkcts-qemu`: qemu.sh, the firmware's directory, then QEMU's arguments, one a line |
| icount (QEMU, arm64) | (userboot started it) | bin/icount alone: `PIE SOURCES user/icount/mark.c SWIFT user/icount/Main.swift user/icount/Spawn.swift`, userboot's loader (`user/lib/loader/{Bootfs,Segments,Program,Linked}.swift`), `system/ld/lib/{Dynamic,Link}.swift`, `lib/elf/Elf/ElfImage.swift`, `lib/ring/Ring/{Ring,RingMemory}.swift`; a release kernel, no self-tests, no debugging syscalls |

## What Croi's boots judged and no boot judges now

A check that Athanor's boots or its kernel's self-tests make in their own way isn't here.

| Croi's test | It judged | Now |
|---|---|---|
| boot-amd-iommu, boot-amd-iommu-xt, boot-intremap-off, and the IOMMU suite in every boot | DMA and interrupts behind VT-d, AMD-Vi (32- and 128-bit remapping entries) and SMMUv3, and interrupts with remapping off | Athanor has no IOMMU: a device's stream takes physical addresses |
| boot-oom | the kernel's watermarks: out of memory is signalled, then the machine reboots | no such boot |
| boot-dbg2-console | the loader's console from DBG2 when SPCR names one too (`loader.console=dbg2`) | the loader asks DBG2 first, then SPCR, and has no option; nothing judges it |
| boot-panic-early | a panic before the log exists is in the next boot's record | `athanor.panic=` panics once the log runs, no earlier |
| boot-panic-masked | a panic while another CPU runs masked holding a lock | no such boot |
| boot-swarm-unlock | an encrypted volume unlocked by a swarm member, nothing typed (`services/swarm/lib/Unlock.swift`): two nodes, the member's port 17021 relayed to the node | nothing: no host test has `UnlockAnswerer` either |
| boot-tls | tls(2) against openssl on the host (above, tls-test) | the host's TLS tests |
| boot-video, boot-sdk | above, video-test and sdk-test | - |
| boot-irq | above, irq-test: a device's interrupt asked for by a program | the drivers' own |
| boot-board | the board's image in QEMU, with an NVMe disk and USB | novirtio boots from NVMe, and usb has the hub and the stick; no board image |
| boot-venus, boot-vkcts | Vulkan through Venus on a Linux host's GPU | `kernel-athanor/tools/check-venus.sh`, by hand; the CTS not at all |
| boot-lean-icount | a boot whose time comes from the instructions run (`-icount shift=auto,sleep=off -rtc clock=vm`). Not amd64's: QEMU 10.2 aborts, `Bad icount read` | - |
| boot-icount | that bin/icount's own checks pass | - |
| boot-terminal-kvm | terminal's budgets under KVM on amd64 | budgets are the board's (vx-bench(1)) |
| tier 1's programs (floor-hello, cxx-hello, swift-hello, gl-test, vulkan-test and the rest of `CROI_TIER1_PROGRAMS`), booted wherever the toolchain was built | C, C++ and full Swift on the system | swift-hello, swift-async and gl-test, in a tree configured with `ATHANOR_TIER1=ON`, which `vx ci` doesn't make |
| rv64's whole suite | `docs/boards/orangepi-rv2/README.md`, "rv64's build and tests, for when it comes back" | rv64 has no kernel |
