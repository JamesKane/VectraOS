# Programs with no Athanor build

What Croi's CMake (`kernel/CMakeLists.txt`, `cmake/Tier1.cmake`) builds and no Athanor image has: how each was built, and what tested it. Their
sources are in the tree. Nothing compiles most of them now, so expect calls of Croi's.

- **To port one:** build it with `croi_user_program(OUT ...)` as below, in `kernel-athanor/devices.cmake` for a driver (its `driver.manifest`
  goes into `_records`) or in the CMake file of the boot that tests it. Then take its row out of here.
- **Modules:** a program names none: `cmake/CroiUser.cmake` finds what it imports. A library directory that is a module there (`drivers/block/lib`,
  as `Sd`) is imported; one that isn't (`drivers/video/lib`) is compiled in, as the sources below say.
- **REPORT** is `user/test/native/Check.swift user/test/report/Report.swift`, the native tests' report.
- **UNMARKED** may be needed: Croi's build didn't take the mark. A module marked UNPORTED in `CroiUser.cmake` (Ld, Hot, GPUClient,
  VulkanDriversNative, GPUCoreMali, Loinnir, RadharcGPU, UIGPU) has to be ported before a program that imports it.
- **Left out:** Croi's own tests that Athanor's suites replace (m2, sys-test, ipc-test, node-test, pci-test, acpi-test, warmboot-test), and
  icount, which waits for the speed pass (`user/icount`).

## Run in QEMU

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| sdhci | `PIE SYS IPC SWIFT drivers/block/sdhci/Main.swift drivers/block/sdhci/lib/*.swift` | sd-test: `drivers/block/sdhci/tests/native/sd-test.manifest`. QEMU: `-device sdhci-pci,sd-spec-version=3` with `-device sd-card,drive=`, and another with `-device emmc,drive=`, each a 64 MiB image of `vx disk` |
| sd-test | `PIE SYS IPC SWIFT drivers/block/sdhci/tests/native/Main.swift REPORT` | as sdhci |
| xhci | `PIE SYS IPC SWIFT drivers/usb/xhci/Main.swift drivers/usb/xhci/lib/*.swift drivers/usb/bus/*.swift drivers/usb/lib/*.swift` | usb-test. QEMU: `-device qemu-xhci,id=usb` |
| usb-test | `PIE SYS IPC SWIFT drivers/usb/tests/native/Main.swift REPORT` | `drivers/usb/tests/native/usb-test.manifest`. QEMU: the stick and a write-protected copy as `-blockdev` nodes `stick` and `stickro`, `-device usb-storage,bus=usb.0,drive=stick,id=stick`; the test pulls it out and puts it back through the monitor |
| ehci | `PIE SYS IPC SWIFT drivers/usb/ehci/Main.swift drivers/usb/ehci/lib/Controller.swift drivers/usb/bus/*.swift drivers/usb/lib/Descriptors.swift drivers/usb/lib/Mass.swift` | no boot test; QEMU has `-device usb-ehci`; the K1 has two |
| edu | `PIE SYS IPC SWIFT drivers/test/edu/Main.swift` | launch-test read its files. QEMU: `-device edu` |
| ramdisk | `PIE SYS IPC SWIFT services/ramdisk/Main.swift` | `services/ramdisk/ramdisk.manifest`; launch-test's, with fs on it |
| time | `PIE SYS SWIFT services/time/Main.swift services/time/lib/RTC.swift` | TimeTests on the host; launch-test on amd64 (`system/launch/tests/native/manifests/time.manifest`), elsewhere `services/time/time-devmgr.manifest` with a clock driver |
| drive | `PIE SYS IPC SWIFT shell/drive/Main.swift shell/drive/lib/*.swift` | DriveTests on the host; run by hand on a desktop, and by `vx bench` on the board |
| send | `PIE SYS IPC SWIFT services/fs/send/Main.swift` | the snapshot part of boot-cpu |
| virtio-gpu | `PIE SYS IPC SWIFT drivers/display/virtio-gpu/*.swift` | display-test (2D), the GPU rows (3D). QEMU, 2D: `-device virtio-gpu-pci,max_outputs=2,edid=on,xres=1024,yres=768` |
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

## Wait for dlopen and hot reload

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| dl-test | `EXPORT_DYNAMIC SYS SWIFT system/ld/tests/native/Main.swift` | needs `lib/libdltest.so` (`dltest.c`) and `lib/libdlswift.so` (SYS, `DlSwift.swift`), both beside its Main.swift |
| link-test | `PIE SYS SWIFT system/ld/tests/linked/Main.swift NEEDS @/liblinkb.so @/liblinka.so` | libraries from `system/ld/tests/native`: liblinkb.so (`linkb.c`), liblinka.so (`linka.c`, NEEDS liblinkb.so) |
| link-stale | `PIE SOURCES system/ld/tests/native/stale.c NEEDS @/stale/liblinkb.so` | linked with another build of liblinkb.so (`linkb.c`, DEFINES LINKB_STALE), which the image lacks; dl-test sees it refused |
| minimal-hot | `PIE SYS IPC EXPORT_DYNAMIC SWIFT sdk/examples/minimal/hot/Main.swift` | its images, made with croi_user_library SYS IPC ONONE from `sdk/examples/minimal/hot/Frame.swift`: libminimalframe.so; libminimalframe2.so (DEFINES HOT_V2); libminimalframe3.so (HOT_LAYOUT2); libhot10k.so (HOT_10K, and 10,000 generated lines: 555 times a struct with a method, an enum and a function that switches over it). `sdk/tests/hot/boot-reload.sh` |
| devloop1, devloop2 | `PIE SYS SWIFT sdk/tests/install/App.swift sdk/tests/install/Version1.swift (or Version2.swift)` | in no image: `vx install` puts them on a node's volume (`sdk/tests/install/boot-devloop.sh`) |

## The GPU (Venus in QEMU on a Linux host, Mali on the Sky1)

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| loinnir-test | `PIE SYS IPC SWIFT graphics/loinnir/tests/native/*.swift graphics/loinnir/tests/native/generated/LoinnirShaders.swift REPORT INCLUDES graphics/vulkan/c/include graphics/venus/c/include` | `graphics/loinnir/tests/native/loinnir-test.manifest`, on the board `loinnir-test-board.manifest` |
| compose-test | `PIE SYS IPC SWIFT services/radharc/tests/gpu/*.swift ui/gpu/tests/native/UIGPUCheck.swift REPORT INCLUDES graphics/vulkan/c/include graphics/venus/c/include` | `services/radharc/tests/gpu/compose-test.manifest`, on the board `compose-test-board.manifest`; the themes platinum-indigo and neon-tab |
| gpu-test | `PIE SYS IPC SWIFT drivers/gpu/tests/native/*.swift drivers/gpu/tests/native/generated/*.swift REPORT graphics/mali/lib/*.swift graphics/compiler/spirv/*.swift graphics/compiler/ir/*.swift graphics/compiler/passes/*.swift graphics/compiler/valhall/*.swift graphics/compiler/valhall/backend/lib/*.swift STACK 1048576` | the board's: `drivers/gpu/tests/native/gpu-test.manifest`; STACK 1048576 |
| mali | `PIE SYS IPC SWIFT drivers/gpu/mali/*.swift drivers/gpu/mali/lib/Link.swift drivers/gpu/mali/lib/MMU.swift drivers/gpu/mali/lib/Mali.swift drivers/gpu/mali/lib/Firmware.swift drivers/gpu/mali/lib/CSF.swift drivers/gpu/mali/lib/CSFHost.swift drivers/gpu/mali/lib/Ring.swift drivers/gpu/mali/lib/VARange.swift drivers/gpu/mali/lib/ASSlots.swift drivers/gpu/mali/lib/Scheduler.swift drivers/gpu/mali/lib/Control.swift drivers/gpu/mali/lib/InterfaceText.swift drivers/gpu/mali/lib/EventLog.swift drivers/gpu/mali/lib/GPUIRQ.swift lib/pagetables/PageTables/*.swift drivers/gpu/mali/lib/Retire.swift` | the board's; firmware from `firmware/packages` |

## The Sky1 (Orange Pi 6 Plus)

| Program | Arguments of `croi_user_program(OUT ...)` | Test, manifest, machine |
|---|---|---|
| board-test | `PIE SYS IPC SWIFT services/board-test/Main.swift REPORT` | `services/board-test/board-test.manifest` |
| twenty | `PIE SYS IPC SWIFT shell/layouts/tests/board/Main.swift` | `shell/layouts/tests/board/twenty.manifest`, drive(1)'s modeswitch |
| linlon | `PIE SYS IPC SWIFT drivers/display/linlon/Main.swift drivers/display/linlon/lib/Linlon.swift` | its `driver.manifest` |
| dptx | `PIE SYS IPC SWIFT drivers/display/dptx/Main.swift drivers/display/dptx/lib/*.swift` | its `driver.manifest` |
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

Their recipes stay in the tree, but no Athanor file includes them yet.

| Program | Recipe | Test, manifest, machine |
|---|---|---|
| vulkan-test, vulkan-present, gl-test | `cmake/Tier1.cmake`: `croi_tier1_c` over `user/tier1/NAME.c` and the shared Vulkan and GLES libraries | `user/tier1/NAME.manifest`, on the board `NAME-board.manifest` |
| kit-gpu-test | `cmake/Tier1.cmake`: `croi_tier1_dynamic` over `ui/kit/tests/native-gpu/Main.swift` REPORT and KitGPU | `ui/kit/tests/native-gpu/kit-gpu-test.manifest` |
| peer-bench, hello-linked, hello-static | `cmake/Tier1.cmake`: `tools/peer-bench/rows.c`, `hello.c` | `tools/peer-bench/peer-bench.manifest`; its budgets, on the board |
| glmark2-es2-vectraos | `cmake/Glmark2.cmake`, `ports/glmark2` | `ports/glmark2/glmark2.manifest` |
| vkmark | `cmake/Vkmark.cmake`, `ports/vkmark` | `ports/vkmark/vkmark.manifest` |
| deqp-vk, vkcts-run | `cmake/VkCts.cmake`, `ports/vk-cts` | `ports/vk-cts/vkcts.manifest`, `lib/vk-cts/shard`; `ports/vk-cts/shards.sh` |

## What goes with them

- **Venus in QEMU:** `-device virtio-gpu-gl-pci,iommu_platform=on,disable-legacy=on,blob=on,venus=on,hostmem=1G -display egl-headless`, and the
  machine's memory a shared `memory-backend-memfd` of its size. `VK_DRIVER_FILES` names the host's driver.
- **Firmware:** the packages of `firmware/packages/*.pkg` whose `arch` is the image's, from `.cache/firmware` (`vx firmware fetch`), at
  `lib/firmware/PATH`: a file whose SHA-256 isn't its record's stops the configure, one that isn't cached is left out, a `.cix` is the host's.
- **A devicetree board's trees:** `vx dtc firmware/dts/PATH -I firmware/dts/include --cc CLANG -o dtb/VENDOR/BOARD.dtb` into the ESP, for each
  platform of `docs/hardware/support.tsv` that names one.
