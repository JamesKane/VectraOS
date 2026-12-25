# Programs in the form VectraOS's have (cmake/CroiUser.cmake): PIEs on the floor (system/sys/floor) and its libc, which the launcher's
# loader (user/lib/loader) loads and links with the libraries in bootfs's lib/. A program is added here with croi_user_program(OUT PIE ...),
# a library with croi_user_library, and both to ATHANOR_PROGRAM_ENTRIES, not to tools/build-user.sh. Included by both arches' files after
# the base bootfs; sets the floor variant, a boot whose base test they are.
# (devices.cmake, included first, sets up the floor and Sys.)

set(_programs ${CMAKE_BINARY_DIR}/programs)
set(ATHANOR_PROGRAM_ENTRIES)
set(ATHANOR_PROGRAM_FILES)
# floor-hello's long double arithmetic is calls on arm64, to compiler-rt's builtins, which come with tier 1's toolchain: without it the
# program and its checks are left out.
file(GLOB _builtins ${PROJECT_SOURCE_DIR}/.cache/toolchain/out/lib/clang/*/lib/${CMAKE_SYSTEM_PROCESSOR}-unknown-vectraos/libclang_rt.builtins.a)
if(_builtins)
  croi_user_program(${_programs}/floor-hello PIE SOURCES ${PROJECT_SOURCE_DIR}/user/tier1/floor-hello.c LIBS ${_builtins})
  list(APPEND ATHANOR_PROGRAM_FILES ${_programs}/floor-hello)
  list(APPEND ATHANOR_PROGRAM_ENTRIES bin/floor-hello=${_programs}/floor-hello etc/manifests/floor-hello.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/floor-hello)
endif()
# The suites of the floor and the libc (user/test/swift). Their long double checks need the builtins too.
if(_builtins)
  set(_suites ${PROJECT_SOURCE_DIR}/user/test/swift)
  croi_user_program(${_programs}/floortest PIE SOURCES ${_suites}/LibcSuite.c ${_suites}/LibcSuiteText.c ${_suites}/LibcReviewSuite.c
    SWIFT ${_suites}/FloorTest.swift ${_suites}/Check.swift ${_suites}/FloorSuite.swift ${_suites}/FloorReviewSuite.swift
          ${_suites}/FutexSuite.swift ${_suites}/StdioSuite.swift ${_suites}/TimeSuite.swift ${_suites}/LibcSuite.swift ${_suites}/LibcReviewSuite.swift
    LIBS ${_builtins})
  list(APPEND ATHANOR_PROGRAM_FILES ${_programs}/floortest)
  list(APPEND ATHANOR_PROGRAM_ENTRIES bin/floortest=${_programs}/floortest etc/manifests/floortest.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/floortest)
endif()
# A thread's floating-point registers, amd64's.
if(CROI_ARCH STREQUAL "amd64")
  set(_suites ${PROJECT_SOURCE_DIR}/user/test/swift)
  croi_user_program(${_programs}/fptest PIE SOURCES ${_suites}/FpSuite.c SWIFT ${_suites}/FpTest.swift ${_suites}/Check.swift ${_suites}/FpSuite.swift)
  list(APPEND ATHANOR_PROGRAM_FILES ${_programs}/fptest)
  list(APPEND ATHANOR_PROGRAM_ENTRIES bin/fptest=${_programs}/fptest etc/manifests/fptest.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/fptest)
endif()
# Two programs and the two libraries they are linked with (D124); linkedshare runs as two services, which share their code.
set(_linked ${PROJECT_SOURCE_DIR}/user/test/linked)
croi_user_library(${_programs}/libsecond.so SOURCES ${_linked}/second.c)
croi_user_library(${_programs}/libfirst.so SOURCES ${_linked}/first.c NEEDS ${_programs}/libsecond.so)
croi_user_program(${_programs}/linked-test PIE SOURCES ${_linked}/linked.c NEEDS ${_programs}/libfirst.so ${_programs}/libsecond.so)
croi_user_program(${_programs}/linkedshare PIE SWIFT ${_linked}/Shared.swift ${PROJECT_SOURCE_DIR}/user/test/swift/Check.swift
                  NEEDS ${_programs}/libfirst.so ${_programs}/libsecond.so)
list(APPEND ATHANOR_PROGRAM_FILES ${_programs}/linked-test ${_programs}/linkedshare ${_programs}/libfirst.so ${_programs}/libsecond.so)
list(APPEND ATHANOR_PROGRAM_ENTRIES bin/linked-test=${_programs}/linked-test lib/libfirst.so=${_programs}/libfirst.so
     lib/libsecond.so=${_programs}/libsecond.so etc/manifests/linked-test.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/linked-test
     bin/linkedshare=${_programs}/linkedshare etc/manifests/linked-first.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/linked-first
     etc/manifests/linked-second.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/linked-second)

# Sys, IPC and Node on the floor, the whole suite in one program that runs as two services.
set(_suites ${PROJECT_SOURCE_DIR}/user/test/swift)
croi_user_program(${_programs}/systest PIE SYS IPC SWIFT ${_suites}/SysTest.swift ${_suites}/Check.swift ${_suites}/SysSuite.swift ${_suites}/ChildSuite.swift
  ${_suites}/NodeSuite.swift ${_suites}/IPCSuite.swift ${PROJECT_SOURCE_DIR}/system/ipc/tests/echo/Echo.swift)
# The bus libraries with the root lease: no devmgr runs in this variant.
croi_user_program(${_programs}/bustest PIE SYS IPC SWIFT ${_suites}/BusSuite.swift ${_suites}/Check.swift)
# The libraries that compute (crypto, 9P and Noise, the pixel kernels), as compiled for the device.
croi_user_program(${_programs}/libtest PIE SYS SWIFT ${_suites}/LibTest.swift ${_suites}/Check.swift ${_suites}/CryptoSuite.swift ${_suites}/GateSuite.swift
  ${_suites}/PixelsSuite.swift)
list(APPEND ATHANOR_PROGRAM_FILES ${_programs}/systest ${_programs}/bustest ${_programs}/libtest)
list(APPEND ATHANOR_PROGRAM_ENTRIES bin/libtest=${_programs}/libtest etc/manifests/lib-suite.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/lib-suite)
list(APPEND ATHANOR_PROGRAM_ENTRIES bin/bustest=${_programs}/bustest etc/manifests/bus-suite.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/bus-suite)
list(APPEND ATHANOR_PROGRAM_ENTRIES bin/systest=${_programs}/systest etc/manifests/sys-serve.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/sys-serve
     etc/manifests/sys-suite.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/sys-suite)

# The floor variant: the base system's kernel, userboot and its tests, and a launch of these programs alone.
set(ATHANOR_FLOOR_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_FLOOR_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_FLOOR_ENTRIES ${ATHANOR_PROGRAM_ENTRIES})
file(GLOB _floor_manifests CONFIGURE_DEPENDS ${CMAKE_CURRENT_LIST_DIR}/manifests-test/*)
athanor_variant(floor ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_FLOOR_ENTRIES}" ${ATHANOR_PROGRAM_FILES} ${_floor_manifests})
if(ATHANOR_QEMU)
  # What the launcher shares: linked-test's and linkedshare's (which runs twice) code and the two libraries', each object's made once however
  # many run it, and so systest's, which runs twice; then one object, mapped once, for each other program: bustest, libtest, floor-hello and floortest
  # with the builtins, fptest on amd64.
  set(_objects 5)
  set(_mapped 11)
  set(_loaded 5)
  set(_others 2)
  if(_builtins)
    math(EXPR _others "${_others} + 2")
  endif()
  if(CROI_ARCH STREQUAL "amd64")
    math(EXPR _others "${_others} + 1")
  endif()
  foreach(_n _objects _mapped _loaded)
    math(EXPR ${_n} "${${_n}} + ${_others}")
  endforeach()
  set(_shared "${_objects} objects \\([0-9]+ pages\\) mapped ${_mapped} times into ${_loaded} programs")
  set(_floor_lines "^linked-test: passed$" "^athanor: launcher: linked-test ended with 0$"
      "^linkedshare: first passed$" "^athanor: launcher: linked-first ended with 0$"
      "^swift: sys passed$" "^swift: node passed$" "^swift: ipc passed$" "^swift: child passed$" "^athanor: launcher: sys-suite ended with 0$"
      "^swift: crypto passed$" "^swift: gate passed$" "^swift: pixels passed$" "^athanor: launcher: lib-suite ended with 0$"
      "^swift: bus passed$" "^athanor: launcher: bus-suite ended with 0$"
      "^linkedshare: second passed$" "^athanor: launcher: linked-second ended with 0$"
      "^athanor: launcher: shared: the code of ${_shared}, [1-9][0-9]* read-only pages from the image, [1-9][0-9]* frames spared; sealed$"
      "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  if(CROI_ARCH STREQUAL "amd64")
    list(APPEND _floor_lines "^swift: fp passed$" "^athanor: launcher: fptest ended with 0$")
  endif()
  if(_builtins)
    list(APPEND _floor_lines "^floor-hello: passed$" "^floor-hello: exit handler$" "^athanor: launcher: floor-hello ended with 0$"
         "^swift: floor passed$" "^swift: floorreview passed$" "^swift: futex passed$" "^swift: stdio passed$" "^swift: time passed$" "^swift: libc passed$"
         "^athanor: launcher: floortest ended with 0$")
  endif()
  add_test(NAME athanor-uefi-boot-floor
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_FLOOR_ESP} ${CROI_EDK2_DIR} 4 ${_floor_lines})
  set_tests_properties(athanor-uefi-boot-floor PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()

# The network: a card's driver, the stack over it and nettest, which uses the stack as its clients do.
set(_repo ${PROJECT_SOURCE_DIR})
croi_user_program(${_programs}/net PIE SYS IPC SWIFT ${_repo}/services/net/Main.swift)
croi_user_program(${_programs}/nettest PIE SYS IPC SWIFT ${_suites}/NetTest.swift ${_suites}/NetSuite.swift ${_suites}/NetLease.swift ${_suites}/Check.swift)

# The net variant: a launch of the network over QEMU's virtio card alone.
set(_manifests ${CMAKE_CURRENT_LIST_DIR}/manifests-test)
# The base entries less their manifests, and devmgr's back with them.
set(_device_manifests ${ATHANOR_DEVICE_ENTRIES})
list(FILTER _device_manifests INCLUDE REGEX "^etc/manifests/")
set(ATHANOR_NET_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_NET_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
set(_net_files)
list(APPEND ATHANOR_NET_ENTRIES ${_device_manifests})
foreach(_p net nettest)
  list(APPEND ATHANOR_NET_ENTRIES bin/${_p}=${_programs}/${_p} etc/manifests/${_p}.manifest=${_manifests}/${_p})
  list(APPEND _net_files ${_programs}/${_p} ${_manifests}/${_p})
endforeach()
athanor_variant(net ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_NET_ENTRIES}" ${_net_files})

# The driver variant: devmgr and its drivers, one of which is killed (user/test/swift/DeviceSuite.swift); QEMU's edu device and its driver; an SD card
# and an eMMC; a disk in memory; and the time service with a clock driver of the test's.
croi_user_program(${_programs}/devicetest PIE SYS IPC SWIFT ${_suites}/DeviceTest.swift ${_suites}/DeviceSuite.swift ${_suites}/Check.swift)
croi_user_program(${_programs}/edu PIE SYS IPC SWIFT ${_repo}/drivers/test/edu/Main.swift)
croi_user_program(${_programs}/sd-test PIE SYS IPC UNMARKED SWIFT ${_repo}/drivers/block/sdhci/tests/native/Main.swift
  ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift)
croi_user_program(${_programs}/usb-test PIE SYS IPC UNMARKED SWIFT ${_repo}/drivers/usb/tests/native/Main.swift
  ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift)
croi_user_program(${_programs}/ramdisk PIE SYS IPC SWIFT ${_repo}/services/ramdisk/Main.swift)
croi_user_program(${_programs}/ramdisktest PIE SYS IPC SWIFT ${_suites}/RamdiskTest.swift ${_suites}/Check.swift)
croi_user_program(${_programs}/timetest PIE SYS IPC SWIFT ${_suites}/TimeTest.swift ${_suites}/Check.swift ${_repo}/services/time/lib/RTC.swift)
set(_edu_index ${CMAKE_BINARY_DIR}/athanor-drivers-edu)
add_custom_command(OUTPUT ${_edu_index}
  COMMAND ${CMAKE_COMMAND} -E cat ${_drivers_index} ${_repo}/drivers/test/edu/driver.manifest > ${_edu_index}
  DEPENDS ${_drivers_index} ${_repo}/drivers/test/edu/driver.manifest)
set(ATHANOR_DRIVER_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_DRIVER_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_DRIVER_ENTRIES ${_device_manifests} bin/devicetest=${_programs}/devicetest
     etc/manifests/devicetest.manifest=${_manifests}/devicetest)
set(_driver_entries ${ATHANOR_DRIVER_ENTRIES})
list(FILTER _driver_entries EXCLUDE REGEX "^etc/drivers=")
list(APPEND _driver_entries etc/drivers=${_edu_index} bin/edu=${_programs}/edu)
set(_driver_files ${_edu_index} ${_programs}/edu ${_programs}/devicetest ${_manifests}/devicetest)
list(APPEND _driver_entries etc/manifests/test-clock.manifest=${_manifests}/test-clock)
list(APPEND _driver_files ${_manifests}/test-clock)
foreach(_p sd-test usb-test ramdisk ramdisktest time timetest)
  list(APPEND _driver_entries bin/${_p}=${_programs}/${_p} etc/manifests/${_p}.manifest=${_manifests}/${_p})
  list(APPEND _driver_files ${_programs}/${_p} ${_manifests}/${_p})
endforeach()
athanor_variant(driver ${ATHANOR_KERNEL_IMAGE} "${_driver_entries}" ${_driver_files})

# The log on a board's screen (console(4)), for the images that have no desktop: it keeps the screen until the machine restarts.
set(ATHANOR_SCREEN_LOG etc/manifests/console.manifest=${_repo}/services/console/console.manifest)

# The usb variant, for a board: devmgr and its drivers, and usbtest, which lists what is on the USB controllers, shows what a keyboard and
# a mouse send for a while and reboots (user/test/swift/UsbTest.swift). It has no fs, so nothing is written.
croi_user_program(${_programs}/usbtest PIE SYS IPC SWIFT ${_suites}/UsbTest.swift)
set(_usb_entries ${ATHANOR_DRIVER_ENTRIES})
list(FILTER _usb_entries EXCLUDE REGEX "devicetest")
list(APPEND _usb_entries ${ATHANOR_SCREEN_LOG} bin/usbtest=${_programs}/usbtest etc/manifests/usbtest.manifest=${_manifests}/usbtest)
athanor_variant(usb ${ATHANOR_KERNEL_IMAGE} "${_usb_entries}" ${_programs}/usbtest ${_manifests}/usbtest)

# The kill variant, for a board: the same with killtest, which kills each PCI driver once while it works and reboots (user/test/swift/KillTest.swift).
# It has no fs and its NVMe driver writes no disk.
croi_user_program(${_programs}/killtest PIE SYS IPC SWIFT ${_suites}/KillTest.swift)
set(_kill_entries ${ATHANOR_DRIVER_ENTRIES})
list(FILTER _kill_entries EXCLUDE REGEX "devicetest")
list(APPEND _kill_entries ${ATHANOR_SCREEN_LOG} bin/killtest=${_programs}/killtest etc/manifests/killtest.manifest=${_manifests}/killtest)
athanor_writes_no_nvme(kill "${_kill_entries}")
athanor_variant(kill ${ATHANOR_KERNEL_IMAGE} "${_kill_entries}" ${_programs}/killtest ${_manifests}/killtest)

# The reboot variant, which a board boots too: the base image with the network over an RTL8126, and a base test that waits for its lease, then
# asks the launcher to reboot (the harness expects QEMU to end by itself).
set(ATHANOR_REBOOT_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_REBOOT_ENTRIES EXCLUDE REGEX "^etc/manifests/base-test[.]manifest=")
list(APPEND ATHANOR_REBOOT_ENTRIES etc/manifests/base-test.manifest=${_manifests}/reboot
     etc/manifests/net.manifest=${_manifests}/net)
set(_reboot_files ${_manifests}/reboot ${_manifests}/net)
foreach(_p net nettest)
  list(APPEND ATHANOR_REBOOT_ENTRIES bin/${_p}=${_programs}/${_p})
  list(APPEND _reboot_files ${_programs}/${_p})
endforeach()
athanor_variant(reboot ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_REBOOT_ENTRIES}" ${_reboot_files})

# The peerbench variant, for a board: tools/peer-bench's file rows on a volume in memory, its reads of the first NVMe disk, and the network up for a
# ping, then a reboot (user/test/rc/peer-bench.rc). Its figures are read on a board; its boot test runs the rows, whatever they say.
croi_user_program(${_programs}/peer-bench PIE SYS IPC MODULES FDIO DEFINES __vectraos__=1 SOURCES ${_repo}/tools/peer-bench/rows.c)
set(_peer_entries ${ATHANOR_DRIVER_ENTRIES})
list(FILTER _peer_entries EXCLUDE REGEX "devicetest")
set(_peer_files ${_programs}/peer-bench ${_programs}/ramdisk ${_programs}/net ${_repo}/user/test/rc/peer-bench.rc ${_manifests}/peer-bench ${_manifests}/net
    ${CMAKE_CURRENT_LIST_DIR}/manifests/ramdisk ${CMAKE_CURRENT_LIST_DIR}/manifests/fs-memory ${CMAKE_CURRENT_LIST_DIR}/manifests/bootfs)
list(APPEND _peer_entries ${ATHANOR_SCREEN_LOG} bin/peer-bench=${_programs}/peer-bench bin/ramdisk=${_programs}/ramdisk bin/net=${_programs}/net
     etc/rc/peer-bench=${_repo}/user/test/rc/peer-bench.rc etc/manifests/peer-bench.manifest=${_manifests}/peer-bench
     etc/manifests/net.manifest=${_manifests}/net etc/manifests/ramdisk.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/ramdisk
     etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-memory etc/manifests/bootfs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/bootfs)
athanor_variant(peerbench ${ATHANOR_KERNEL_IMAGE} "${_peer_entries}" ${_peer_files})
list(FILTER _peer_entries EXCLUDE REGEX "^etc/manifests/(peer-bench|net)[.]manifest=")
athanor_variant(peershort ${ATHANOR_KERNEL_IMAGE} "${_peer_entries};etc/manifests/peer-bench.manifest=${_manifests}/peer-bench-short" ${_peer_files}
                ${_manifests}/peer-bench-short)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-peershort
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_PEERSHORT_ESP} ${CROI_EDK2_DIR} 4
                   "^console: the system log on the screen, " "^budget name=peer.small_read " "^budget name=peer.read_4k " "^budget name=peer.tree_walk " "^peer-bench: no disk to read"
                   "^peer-bench: the rows are done$" "^athanor: launcher: rebooting$")
  set_tests_properties(athanor-uefi-boot-peershort PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_EXPECT_EXIT=1")
endif()

# The smooth variant, for a board: the desktop on the boot framebuffer with a volume in memory, a window drawing and a tone playing
# (user/test/swift/SmoothTest.swift) while files are saved, first with nothing else running and then beside a busy thread on every core
# (user/test/rc/smooth.rc); then a reboot. Its figures are read on a board.
croi_user_program(${_programs}/smoothtest PIE SYS IPC SWIFT ${_suites}/SmoothTest.swift)
set(_smooth_entries ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER _smooth_entries EXCLUDE REGEX "^etc/manifests/(desktop-test|base-test|log-test|plumb-test|crasher|flaky|levels|levels-warn|wedge|cpu|fs)[.]manifest=")
list(APPEND _smooth_entries bin/ramdisk=${_programs}/ramdisk etc/manifests/ramdisk.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/ramdisk
     etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-memory bin/peer-bench=${_programs}/peer-bench bin/smoothtest=${_programs}/smoothtest
     etc/rc/smooth=${_repo}/user/test/rc/smooth.rc etc/manifests/smoothtest.manifest=${_manifests}/smoothtest etc/manifests/smooth.manifest=${_manifests}/smooth)
athanor_variant(smooth ${ATHANOR_KERNEL_IMAGE} "${_smooth_entries}" ${_programs}/ramdisk ${_programs}/peer-bench ${_programs}/smoothtest
                ${_repo}/user/test/rc/smooth.rc ${_manifests}/smoothtest ${_manifests}/smooth ${CMAKE_CURRENT_LIST_DIR}/manifests/ramdisk
                ${CMAKE_CURRENT_LIST_DIR}/manifests/fs-memory)

# The bench variant (callbench(8)): that program alone in userboot's place, which prints what the kernel's calls cost and resets the machine. No
# test boots it: its figures are read on a board. A tree without CROI_DEBUG has the kernel as it ships.
athanor_variant(bench ${ATHANOR_KERNEL_IMAGE} "athanor/userboot=${CMAKE_BINARY_DIR}/athanor-callbench.elf")

if(ATHANOR_QEMU)
  # edu's DMA names 28 bits of address, and arm64's RAM starts above them.
  set(_edu_dma "dma 4096 bytes there and back at 0x[0-9a-f]+")
  if(CROI_ARCH STREQUAL "arm64")
    set(_edu_dma "no memory below 0x10000000 for its DMA")
  endif()
  add_test(NAME athanor-uefi-boot-net
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-net.sh ${ATHANOR_NET_ESP} ${CROI_EDK2_DIR} 4
                   "^virtio-net: mac 52:54:00:12:34:56, mtu 1500, link up, MSI-X$" "^net: 10\\.0\\.2\\.15/24 by DHCP$"
                   "^swift: net passed$" "^athanor: launcher: nettest ended with 0$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-net PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
  add_test(NAME athanor-uefi-boot-driver
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-driver.sh ${ATHANOR_DRIVER_ESP} ${CROI_EDK2_DIR} 4 ${VX}
                   "^devmgr: virtio-blk-[0-9a-f:.]+ is dev/sdF0$" "^swift: device passed$" "^athanor: launcher: devicetest ended with 0$"
                   "^edu: edu 1.0, live, 10! = 3628800, config 1234:11e8, bars 0, confined, MSI 100 taken, ${_edu_dma}$"
                   "^sdhci: SD card .*, coherent DMA; 1 partition\\(s\\)$" "^sdhci: eMMC .*, coherent DMA; 1 partition\\(s\\)$"
                   "^sd-test: passed \\([0-9]+ checks\\)$" "^athanor: launcher: sd-test ended with 0$"
                   "^xhci: pci, MSI-X; xHCI " "^usb-test: passed \\([0-9]+ checks\\)$" "^athanor: launcher: usb-test ended with 0$" "^xhci: told to stop: the controller is halted$"
                   "^swift: ramdisk passed$" "^athanor: launcher: ramdisktest ended with 0$"
                   "^swift: time service passed$" "^athanor: launcher: timetest ended with 0$"
                   "^athanor: launcher: hardware: the root lease is devmgr's; the launcher holds [1-9] traps and no lease$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-driver PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120")
  add_test(NAME athanor-uefi-boot-kill COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-kill.sh ${ATHANOR_KILL_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-kill PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120")
  # A mouse on a hub of xhci's (port 4 is root port 8, the USB 2 half) and a keyboard on ehci, there from the start; the keyboard is typed on once the test says it listens.
  add_test(NAME athanor-uefi-boot-usb
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_USB_ESP} ${CROI_EDK2_DIR} 4
                   "^usbtest:   port 8: [0-9a-f:]+ .* speed, slot [0-9]+: hub, [0-9]+ ports$" "^usbtest:   port 8[.]1: .*: mouse" "^usbtest:   EHCI 1[.]0, [0-9]+ ports$" "^usbtest:   port 1: .* high speed, slot 1: keyboard$"
                   "^usbtest: 2 controllers, 3 devices; keys and pointer moves are shown for 15 s$" "^usbtest: key: ka$"
                   "^usbtest: ehci-[0-9a-f:.]+: keys to kbdfs [1-9][0-9]*, refused 0$" "^usbtest: rebooting$" "athanor: launcher: rebooting$")
  set_tests_properties(athanor-uefi-boot-usb PROPERTIES ENVIRONMENT
                       "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_EXPECT_EXIT=1;ATHANOR_USB=1;ATHANOR_USB_INPUT=1;ATHANOR_TYPE=^usbtest: 2 controllers=>a")
endif()

# The nvme driver again (devices.cmake has the one every image gets), but for the constant that lets it write the scratch disk: for the scratch
# variant alone (variant.cmake). And sdtest, which uses the disks as their clients do.
croi_user_program(${_programs}/nvme-scratch PIE SYS IPC SWIFT ${_repo}/drivers/block/nvme/Main.swift ${_repo}/drivers/block/nvme/scratch/Scratch.swift ${_nvme})
croi_user_program(${_programs}/sdtest PIE SYS IPC SWIFT ${_suites}/SdTest.swift ${_suites}/SdSuite.swift ${_suites}/EndSuite.swift ${_suites}/Check.swift)
# And devmgr, but that a test can end it.
croi_user_program(${_programs}/devmgr-ends PIE SYS IPC SWIFT ${_devmgr} ${_repo}/drivers/devmgr/ending/Ending.swift)

# The test's driver that takes the memory another's leaves (canary(3)), which has edu's device here.
croi_user_program(${_programs}/canary PIE SYS IPC SWIFT ${_repo}/drivers/test/canary/Main.swift)
set(_canary_index ${CMAKE_BINARY_DIR}/athanor-drivers-canary)
add_custom_command(OUTPUT ${_canary_index}
  COMMAND ${CMAKE_COMMAND} -E cat ${_drivers_index} ${_manifests}/canary-driver > ${_canary_index}
  DEPENDS ${_drivers_index} ${_manifests}/canary-driver)

# The block variant: devmgr, its drivers and sdtest alone; every NVMe disk is read-only, as in any image. The scratch variant is the
# same with the driver that may write the scratch disk, a devmgr that a test can end, and fs: two tests' boots in one image, as no other may hold that driver.
set(ATHANOR_BLOCK_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_BLOCK_ENTRIES EXCLUDE REGEX "^etc/manifests/|^etc/drivers=|^lib/(fonts|theme)/")
list(APPEND ATHANOR_BLOCK_ENTRIES bin/sdtest=${_programs}/sdtest bin/canary=${_programs}/canary etc/drivers=${_canary_index} ${_device_manifests})
set(ATHANOR_SCRATCH_ENTRIES ${ATHANOR_BLOCK_ENTRIES} etc/manifests/sdtest.manifest=${_manifests}/sdtest-scratch etc/manifests/fs.manifest=${_manifests}/fs-scratch)
list(APPEND ATHANOR_BLOCK_ENTRIES etc/manifests/sdtest.manifest=${_manifests}/sdtest)
athanor_variant(block ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_BLOCK_ENTRIES}" ${_canary_index} ${_programs}/canary ${_programs}/sdtest ${_manifests}/sdtest)
list(TRANSFORM ATHANOR_SCRATCH_ENTRIES REPLACE "^bin/nvme=.*" "bin/nvme=${_programs}/nvme-scratch")
list(TRANSFORM ATHANOR_SCRATCH_ENTRIES REPLACE "^bin/devmgr=.*" "bin/devmgr=${_programs}/devmgr-ends")
athanor_variant(scratch ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_SCRATCH_ENTRIES}" ${_canary_index} ${_programs}/canary ${_programs}/sdtest ${_programs}/nvme-scratch
                ${_programs}/devmgr-ends ${_manifests}/sdtest-scratch ${_manifests}/fs-scratch)
athanor_writes_no_nvme(base "${ATHANOR_BOOTFS_ENTRIES};${ATHANOR_USER_ELFS}")
athanor_writes_no_nvme(device "${ATHANOR_DEVICE_ENTRIES};${ATHANOR_DEVICE_FILES}")
athanor_writes_no_nvme(apps "${ATHANOR_APPS_ENTRIES}")
if(ATHANOR_QEMU)
  foreach(_v block scratch)
    string(TOUPPER ${_v} _upper)
    add_test(NAME athanor-uefi-boot-${_v}
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-block.sh ${ATHANOR_${_upper}_ESP} ${CROI_EDK2_DIR} 4 ${VX} ${_v})
    set_tests_properties(athanor-uefi-boot-${_v} PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120")
  endforeach()
  add_test(NAME athanor-uefi-boot-ends COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-ends.sh ${ATHANOR_SCRATCH_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-ends PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120")
endif()

# The stdio variant: rc running a script of redirections and pipelines with programs of its own, FDIO's C names over a tree
# (system/fdio's fdio-test), and posix_spawn (spawn-test, started by the launcher and by rc), dlopen (dltest), over the boot image's files and a directory to write in alone.
croi_user_program(${_programs}/rctools PIE SYS IPC SWIFT ${_suites}/RcTools.swift)
croi_user_program(${_programs}/t-cwd PIE SOURCES ${_repo}/user/test/rc/cwd.c)
croi_user_program(${_programs}/fdio-test PIE SYS IPC UNMARKED SWIFT ${_repo}/system/fdio/tests/native/Main.swift)
croi_user_program(${_programs}/spawn-test PIE SYS IPC MODULES FDIO SOURCES ${_repo}/user/tier1/spawn-test.c)
# dlopen: a program that exports its runtime, and the two libraries it loads.
croi_user_library(${_programs}/libdltest.so SOURCES ${_repo}/system/ld/tests/native/dltest.c)
croi_user_library(${_programs}/libdlswift.so SYS SWIFT ${_repo}/system/ld/tests/native/DlSwift.swift)
croi_user_program(${_programs}/dltest PIE EXPORT_DYNAMIC SYS SWIFT ${_suites}/DlTest.swift ${_suites}/Check.swift)
# A program linked against two libraries, each with TLS and a constructor, which dlopen finds loaded; and one linked against a build of one of them
# that the image doesn't have.
set(_linking ${_repo}/system/ld/tests/native)
croi_user_library(${_programs}/liblinkb.so SOURCES ${_linking}/linkb.c)
croi_user_library(${_programs}/liblinka.so SOURCES ${_linking}/linka.c NEEDS ${_programs}/liblinkb.so)
croi_user_library(${_programs}/stale/liblinkb.so SOURCES ${_linking}/linkb.c DEFINES LINKB_STALE)
croi_user_program(${_programs}/link-test PIE SYS SWIFT ${_repo}/system/ld/tests/linked/Main.swift NEEDS ${_programs}/liblinkb.so ${_programs}/liblinka.so)
croi_user_program(${_programs}/link-stale PIE SOURCES ${_linking}/stale.c NEEDS ${_programs}/stale/liblinkb.so)
set(ATHANOR_STDIO_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_STDIO_ENTRIES EXCLUDE REGEX "^etc/manifests/|^etc/rc/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_STDIO_ENTRIES bin/fdio-test=${_programs}/fdio-test bin/spawn-test=${_programs}/spawn-test bin/t-cwd=${_programs}/t-cwd bin/dltest=${_programs}/dltest
     lib/libdltest.so=${_programs}/libdltest.so lib/libdlswift.so=${_programs}/libdlswift.so lib/liblinka.so=${_programs}/liblinka.so
     lib/liblinkb.so=${_programs}/liblinkb.so bin/link-test=${_programs}/link-test bin/link-stale=${_programs}/link-stale etc/rc/stdio=${_repo}/user/test/rc/stdio.rc
     etc/manifests/bootfs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/bootfs)
foreach(_t cat upper count one yes three turns err code says fails mkdir rm tree fault killed sleep in has)
  list(APPEND ATHANOR_STDIO_ENTRIES bin/t-${_t}=${_programs}/rctools)
endforeach()
set(_stdio_files ${_programs}/rctools ${_programs}/t-cwd ${_programs}/fdio-test ${_programs}/spawn-test ${_programs}/dltest ${_programs}/libdltest.so ${_programs}/libdlswift.so ${_programs}/liblinka.so ${_programs}/liblinkb.so ${_programs}/link-test
    ${_programs}/link-stale ${_repo}/user/test/rc/stdio.rc)
foreach(_m t-tree rc-test fdio-test spawn-test dltest link-test)
  list(APPEND ATHANOR_STDIO_ENTRIES etc/manifests/${_m}.manifest=${_manifests}/${_m})
  list(APPEND _stdio_files ${_manifests}/${_m})
endforeach()
athanor_variant(stdio ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_STDIO_ENTRIES}" ${_stdio_files})
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-stdio
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_STDIO_ESP} ${CROI_EDK2_DIR} 4
                   "^fdio-test: ([0-9]+) of \\1 checks passed$" "^athanor: launcher: fdio-test ended with 0$"
                   "^spawn-test: passed$" "^athanor: launcher: spawn-test ended with 0$"
                   "^swift: dl passed$" "^athanor: launcher: dltest ended with 0$"
                   "^link-test: ([0-9]+) of \\1 checks passed$" "^athanor: launcher: link-test ended with 0$"
                   "^rc-test: ok: a writer whose reader has gone$" "^rc-test: passed$" "^athanor: launcher: rc-test ended with 0$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-stdio PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()

# fs(4)'s files, mapped by a client.
include(${CMAKE_CURRENT_LIST_DIR}/files-test.cmake)

# The launcher's apps on the volume, and a volume that is locked.
include(${CMAKE_CURRENT_LIST_DIR}/launch-test.cmake)
