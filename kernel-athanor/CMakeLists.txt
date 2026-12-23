# The Athanor kernel (docs/athanor-rework-scope.md), for arm64 here and for amd64
# in amd64.cmake. Lifted from ../Athanor-workspace (IMPORTS.tsv): one Embedded Swift
# module plus assembly, built by tools/build-kernel.sh with this build's toolchain. It runs
# on QEMU virt (AArch64) through `-kernel`, and through the loader (below).
if(CROI_ARCH STREQUAL "amd64")
  include(${CMAKE_CURRENT_LIST_DIR}/amd64.cmake)
  return()
endif()
if(NOT CROI_ARCH STREQUAL "arm64")
  message(FATAL_ERROR "Athanor builds for amd64 and arm64 only (got '${CROI_ARCH}')")
endif()

set(ATHANOR_ELF ${CMAKE_BINARY_DIR}/athanor/athanor.elf)
file(GLOB_RECURSE _athanor_sources CONFIGURE_DEPENDS
     ${CMAKE_CURRENT_SOURCE_DIR}/kernel/*.swift ${CMAKE_CURRENT_SOURCE_DIR}/kernel/*.S
     ${CMAKE_CURRENT_SOURCE_DIR}/kernel/*.h ${CMAKE_CURRENT_SOURCE_DIR}/kernel/*.ld
     ${CMAKE_CURRENT_SOURCE_DIR}/lib/*.swift)

add_custom_command(OUTPUT ${ATHANOR_ELF}
  COMMAND ${CMAKE_COMMAND} -E env
          ATHANOR_TOOLCHAIN_BIN=${CROI_TOOLCHAIN_DIR}/usr/bin ATHANOR_OUT=${CMAKE_BINARY_DIR}/athanor
          ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-kernel.sh
  DEPENDS ${_athanor_sources} ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-kernel.sh
  COMMENT "Building the Athanor kernel")
add_custom_target(athanor-kernel ALL DEPENDS ${ATHANOR_ELF})

# The kernel's sources (both arches') name no device of a board by address.
add_test(NAME athanor-addresses COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-addresses.sh ${CMAKE_CURRENT_SOURCE_DIR}/kernel)

find_program(ATHANOR_QEMU qemu-system-aarch64)
if(ATHANOR_QEMU)
  add_test(NAME athanor-boot
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot.sh ${ATHANOR_ELF} 4 4)
  # EN-12: the check must be able to fail. One core cannot report four.
  add_test(NAME athanor-boot-control
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot.sh ${ATHANOR_ELF} 1 4)
  set_tests_properties(athanor-boot-control PROPERTIES WILL_FAIL TRUE)
  set_tests_properties(athanor-boot athanor-boot-control PROPERTIES
                       ENVIRONMENT ATHANOR_BOOT_SECONDS=20)
endif()

# Through the loader (boot/Loader/AthanorProfile.swift): the board's layout (RAM at 0x1_0000_0000, `build-kernel.sh --board`),
# started from an ESP by the UEFI loader under edk2, as on the Orange Pi 6 Plus. The ESP holds the loader and the kernel only.
set(ATHANOR_BOARD_ELF ${CMAKE_BINARY_DIR}/athanor-board/athanor.elf)
set(ATHANOR_KERNEL_ENV)
set(ATHANOR_KERNEL_CHECKS                          # every kernel: nothing in it counts references
    COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DIMAGE=${ATHANOR_BOARD_ELF} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoArc.cmake)
if(NOT CROI_DEBUG)                                  # the release build (D209): the self-tests and the harness are not in the kernel
  set(ATHANOR_KERNEL_ENV KERNEL_SDEFS=-DATHANOR_RELEASE)
  list(APPEND ATHANOR_KERNEL_CHECKS
      COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DIMAGE=${ATHANOR_BOARD_ELF} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoSelfTests.cmake
      COMMAND ${CMAKE_COMMAND} -DOBJCOPY=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-objcopy -DIMAGE=${ATHANOR_BOARD_ELF} -DARCH=${CROI_ARCH} -P ${PROJECT_SOURCE_DIR}/cmake/CheckKernelSize.cmake)
endif()
add_custom_command(OUTPUT ${ATHANOR_BOARD_ELF}
  COMMAND ${CMAKE_COMMAND} -E env ${ATHANOR_KERNEL_ENV}
          ATHANOR_TOOLCHAIN_BIN=${CROI_TOOLCHAIN_DIR}/usr/bin ATHANOR_OUT=${CMAKE_BINARY_DIR}/athanor-board
          ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-kernel.sh --board
  ${ATHANOR_KERNEL_CHECKS}
  DEPENDS ${_athanor_sources} ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-kernel.sh ${PROJECT_SOURCE_DIR}/cmake/CheckNoArc.cmake ${PROJECT_SOURCE_DIR}/cmake/CheckNoSelfTests.cmake ${PROJECT_SOURCE_DIR}/cmake/CheckKernelSize.cmake
  COMMENT "Building the Athanor kernel for the board's layout")
# A program's sources are what tools/build-user.sh says it used (its depfile); the modules they share are compiled once, in user-cache.
set(ATHANOR_USER_PROGRAMS userboot hello crash floor status nodecat echod echocall echocount nodesrv nodeget hwprobe conformance smpstress callbench fbprobe pageuser gfxprobe dispatchtest inputprobe launcher flaky plumbprobe logprobe)
set(ATHANOR_USER_ELFS)
foreach(_p ${ATHANOR_USER_PROGRAMS})
  set(_elf ${CMAKE_BINARY_DIR}/athanor-${_p}.elf)
  add_custom_command(OUTPUT ${_elf}
    COMMAND ${CMAKE_COMMAND} -E env ATHANOR_TOOLCHAIN_BIN=${CROI_TOOLCHAIN_DIR}/usr/bin ATHANOR_USER_CACHE=${CMAKE_BINARY_DIR}/user-cache
            ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-user.sh arm64 ${_p} ${_elf}
    DEPENDS vx ${CROI_IPC_PLUGIN} ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-user.sh
    DEPFILE ${_elf}.d
    COMMENT "Building the user program ${_p}")
  list(APPEND ATHANOR_USER_ELFS ${_elf})
endforeach()
set(ATHANOR_USERBOOT ${CMAKE_BINARY_DIR}/athanor-userboot.elf)
# A bootfs image (vx mkbootfs) of one real file, the kernel's own ELF: big enough to span pages, and a file the test can read back.
include(${CMAKE_CURRENT_LIST_DIR}/devices.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/files.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/desktop.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/shell.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/link.cmake)
list(APPEND ATHANOR_USER_ELFS ${ATHANOR_DEVICE_FILES} ${ATHANOR_DESKTOP_FILES} ${ATHANOR_SHELL_FILES})
# The faces Radharc draws frames with: the base theme names IBM Plex Sans and Mono.
set(ATHANOR_FONT_ARGS "")
file(GLOB _faces ${CMAKE_CURRENT_LIST_DIR}/../data/fonts/*/*.ttf ${CMAKE_CURRENT_LIST_DIR}/../data/fonts/*/*.otf)
foreach(path ${_faces})
  get_filename_component(file ${path} NAME)
  get_filename_component(dir ${path} DIRECTORY)
  get_filename_component(family ${dir} NAME)
  list(APPEND ATHANOR_FONT_ARGS lib/fonts/${family}/${file}=${path})
endforeach()
foreach(theme platinum-indigo neon-tab)
  list(APPEND ATHANOR_FONT_ARGS lib/theme/${theme}=${CMAKE_CURRENT_LIST_DIR}/../ui/theme/themes/${theme})
endforeach()
set(ATHANOR_BOOTFS ${CMAKE_BINARY_DIR}/athanor-bootfs.img)
set(ATHANOR_BOOTFS_ENTRIES athanor/kernel.elf=${ATHANOR_BOARD_ELF} athanor/userboot=${CMAKE_BINARY_DIR}/athanor-userboot.elf athanor/hello=${CMAKE_BINARY_DIR}/athanor-hello.elf athanor/crash=${CMAKE_BINARY_DIR}/athanor-crash.elf athanor/floor=${CMAKE_BINARY_DIR}/athanor-floor.elf athanor/status=${CMAKE_BINARY_DIR}/athanor-status.elf athanor/nodecat=${CMAKE_BINARY_DIR}/athanor-nodecat.elf athanor/echod=${CMAKE_BINARY_DIR}/athanor-echod.elf athanor/echocall=${CMAKE_BINARY_DIR}/athanor-echocall.elf athanor/echocount=${CMAKE_BINARY_DIR}/athanor-echocount.elf athanor/nodesrv=${CMAKE_BINARY_DIR}/athanor-nodesrv.elf athanor/nodeget=${CMAKE_BINARY_DIR}/athanor-nodeget.elf athanor/hwprobe=${CMAKE_BINARY_DIR}/athanor-hwprobe.elf athanor/conformance=${CMAKE_BINARY_DIR}/athanor-conformance.elf athanor/smpstress=${CMAKE_BINARY_DIR}/athanor-smpstress.elf athanor/fbprobe=${CMAKE_BINARY_DIR}/athanor-fbprobe.elf athanor/pageuser=${CMAKE_BINARY_DIR}/athanor-pageuser.elf athanor/gfxprobe=${CMAKE_BINARY_DIR}/athanor-gfxprobe.elf athanor/dispatchtest=${CMAKE_BINARY_DIR}/athanor-dispatchtest.elf athanor/inputprobe=${CMAKE_BINARY_DIR}/athanor-inputprobe.elf athanor/launcher=${CMAKE_BINARY_DIR}/athanor-launcher.elf athanor/flaky=${CMAKE_BINARY_DIR}/athanor-flaky.elf etc/manifests/flaky.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/flaky etc/manifests/crasher.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/crasher etc/manifests/fs.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/fs etc/manifests/radharc.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/radharc etc/manifests/desktop-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/desktop-test etc/manifests/base-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/base-test etc/rc/base-test=${CMAKE_CURRENT_SOURCE_DIR}/scripts/base-test etc/rc/say=${CMAKE_CURRENT_SOURCE_DIR}/scripts/say athanor/plumbprobe=${CMAKE_BINARY_DIR}/athanor-plumbprobe.elf etc/manifests/plumb-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/plumb-test athanor/logprobe=${CMAKE_BINARY_DIR}/athanor-logprobe.elf etc/manifests/log-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/log-test bin/log-test=${_programs}/log-test bin/wedge=${_programs}/wedge etc/manifests/levels.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/levels etc/manifests/levels-warn.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/levels-warn etc/manifests/wedge.manifest=${PROJECT_SOURCE_DIR}/services/board-test/wedge/wedge.manifest etc/manifests/bootfs.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/bootfs etc/manifests/cpu.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/cpu ${ATHANOR_DEVICE_ENTRIES} ${ATHANOR_DESKTOP_ENTRIES} ${ATHANOR_SHELL_ENTRIES} ${ATHANOR_FONT_ARGS} etc/manifests/console.manifest=${PROJECT_SOURCE_DIR}/services/console/console.manifest etc/manifests/plumber.manifest=${PROJECT_SOURCE_DIR}/services/plumber/plumber.manifest)
file(GLOB _athanor_manifests CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/manifests/* ${CMAKE_CURRENT_SOURCE_DIR}/scripts/*)
add_custom_command(OUTPUT ${ATHANOR_BOOTFS}
  COMMAND ${VX} mkbootfs ${ATHANOR_BOOTFS} ${ATHANOR_BOOTFS_ENTRIES}
  DEPENDS vx ${VX} ${ATHANOR_BOARD_ELF} ${ATHANOR_USER_ELFS} ${_athanor_manifests}
  COMMENT "Making the Athanor test bootfs")
# The kernel command line the handoff carries (\croi\cmdline; the file ends in a newline, as croi's does).
set(ATHANOR_CMDLINE "athanor.test=handoff athanor.answer=42")
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-cmdline CONTENT "${ATHANOR_CMDLINE}\n")
set(ATHANOR_ESP ${CMAKE_BINARY_DIR}/esp-athanor)
add_custom_target(athanor-esp ALL
  COMMAND ${CMAKE_COMMAND} -E make_directory ${ATHANOR_ESP}/EFI/BOOT ${ATHANOR_ESP}/croi
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
          $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${ATHANOR_ESP}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
  COMMAND ${CMAKE_COMMAND} -E copy_if_different ${ATHANOR_BOARD_ELF} ${ATHANOR_ESP}/croi/kernel.elf
  COMMAND ${CMAKE_COMMAND} -E copy_if_different ${ATHANOR_BOOTFS} ${ATHANOR_ESP}/croi/bootfs.img
  COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/athanor-cmdline ${ATHANOR_ESP}/croi/cmdline
  DEPENDS loader-efi ${ATHANOR_BOARD_ELF} ${ATHANOR_BOOTFS}
  COMMENT "Assembling the Athanor EFI system partition")
# The apps variant: the desktop-test replaced by the shell apps in windows, each saying in the log that it drew.
string(REPLACE "etc/manifests/desktop-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/desktop-test" "etc/manifests/about.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/about" ATHANOR_APPS_ENTRIES "${ATHANOR_BOOTFS_ENTRIES}")
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/desktop-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/apps-test)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/preferences.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/preferences)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/guide.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/guide lib/man/1/cat=${CMAKE_CURRENT_SOURCE_DIR}/../man/1/cat lib/man/4/launcher=${CMAKE_CURRENT_SOURCE_DIR}/../man/4/launcher lib/man/4/about=${CMAKE_CURRENT_SOURCE_DIR}/../man/4/about)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/tracker.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/tracker)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/deskbar.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/deskbar)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/terminal.manifest=${PROJECT_SOURCE_DIR}/shell/terminal/terminal.manifest bin/crash-victim=${_programs}/crash-victim)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/notices.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/notices)
list(APPEND ATHANOR_APPS_ENTRIES etc/manifests/inspector.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/inspector)
# The plumber with the data volume, for its isfile and isdir.
string(REPLACE "etc/manifests/plumber.manifest=${PROJECT_SOURCE_DIR}/services/plumber/plumber.manifest" "etc/manifests/plumber.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/plumber" ATHANOR_APPS_ENTRIES "${ATHANOR_APPS_ENTRIES}")
set(ATHANOR_APPS_BOOTFS ${CMAKE_BINARY_DIR}/athanor-apps-bootfs.img)
add_custom_command(OUTPUT ${ATHANOR_APPS_BOOTFS}
  COMMAND ${VX} mkbootfs ${ATHANOR_APPS_BOOTFS} ${ATHANOR_APPS_ENTRIES}
  DEPENDS vx ${VX} ${ATHANOR_BOARD_ELF} ${ATHANOR_USER_ELFS} ${_athanor_manifests} ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/about ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/apps-test
  COMMENT "Making the Athanor apps-test bootfs")
set(ATHANOR_APPS_ESP ${CMAKE_BINARY_DIR}/esp-athanor-apps)
add_custom_target(athanor-apps-esp ALL
  COMMAND ${CMAKE_COMMAND} -E make_directory ${ATHANOR_APPS_ESP}/EFI/BOOT ${ATHANOR_APPS_ESP}/croi
  COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${ATHANOR_APPS_ESP}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
  COMMAND ${CMAKE_COMMAND} -E copy_if_different ${ATHANOR_BOARD_ELF} ${ATHANOR_APPS_ESP}/croi/kernel.elf
  COMMAND ${CMAKE_COMMAND} -E copy_if_different ${ATHANOR_APPS_BOOTFS} ${ATHANOR_APPS_ESP}/croi/bootfs.img
  COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/athanor-cmdline ${ATHANOR_APPS_ESP}/croi/cmdline
  DEPENDS loader-efi ${ATHANOR_BOARD_ELF} ${ATHANOR_APPS_BOOTFS})
# The fat variant: fatfs serves the test disk's ESP at /mnt/esp, in the cpu link's namespace.
include(${CMAKE_CURRENT_LIST_DIR}/variant.cmake)
string(REPLACE "etc/manifests/cpu.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/cpu" "etc/manifests/cpu.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/cpu-fat" ATHANOR_FAT_ENTRIES "${ATHANOR_BOOTFS_ENTRIES}")
list(APPEND ATHANOR_FAT_ENTRIES etc/manifests/fatfs.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/fatfs)
athanor_variant(fat ${ATHANOR_BOARD_ELF} "${ATHANOR_FAT_ENTRIES}" ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/cpu-fat ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/fatfs)
set(ATHANOR_KERNEL_IMAGE ${ATHANOR_BOARD_ELF})
# The system the installer installs.
include(${CMAKE_CURRENT_LIST_DIR}/installed.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/plain.cmake)
# The install variant: the stick's system. Its bootfs holds the installer and, in lib/install, the system to install (the installed variant: its loader,
# kernel, bootfs and command line); the install itself is run over the cpu link.
file(WRITE ${CMAKE_BINARY_DIR}/athanor-install-files "loader.efi EFI/vectra/${CROI_EFI_BOOT_NAME}\nkernel.elf croi/kernel.elf\nbootfs.img croi/bootfs.img\ncmdline croi/cmdline\n")
string(REPLACE "etc/manifests/base-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/base-test" "etc/manifests/base-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/install-base" ATHANOR_INSTALL_ENTRIES "${ATHANOR_BOOTFS_ENTRIES}")
# No desktop and no volume: their devices would hold interrupt lines the disks need (a line has one owner), and the cpu link serves without them.
list(FILTER ATHANOR_INSTALL_ENTRIES EXCLUDE REGEX "^etc/manifests/(radharc|console|desktop-test|log-test|levels|levels-warn|wedge|fs|cpu)[.]manifest=")
list(APPEND ATHANOR_INSTALL_ENTRIES etc/manifests/cpu.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/cpu-install)
list(APPEND ATHANOR_INSTALL_ENTRIES lib/install/files=${CMAKE_BINARY_DIR}/athanor-install-files lib/install/loader.efi=$<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE>
     lib/install/kernel.elf=${ATHANOR_BOARD_ELF} lib/install/bootfs.img=${ATHANOR_INSTALLED_BOOTFS} lib/install/cmdline=${CMAKE_BINARY_DIR}/athanor-cmdline)
athanor_variant(install ${ATHANOR_BOARD_ELF} "${ATHANOR_INSTALL_ENTRIES}" ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/install-base ${ATHANOR_INSTALLED_BOOTFS} ${CMAKE_BINARY_DIR}/athanor-cmdline)

# The slots variant: an installed system (its ESP is the disk's, which the test makes with install-stick.sh) with fatfs on that ESP (`esp`), update, and the
# launcher's commit; no desktop and no volume, as the install variant.
string(REPLACE "etc/manifests/base-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests/base-test" "etc/manifests/base-test.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/slots-base" ATHANOR_SLOTS_ENTRIES "${ATHANOR_BOOTFS_ENTRIES}")
list(FILTER ATHANOR_SLOTS_ENTRIES EXCLUDE REGEX "^etc/manifests/(radharc|console|desktop-test|log-test|levels|levels-warn|wedge|fs|cpu)[.]manifest=|^lib/(fonts|theme)/")
list(APPEND ATHANOR_SLOTS_ENTRIES etc/manifests/cpu.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/cpu-slots etc/manifests/esp.manifest=${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest
     etc/manifests/autocommit.manifest=${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/autocommit)
athanor_variant(slots ${ATHANOR_BOARD_ELF} "${ATHANOR_SLOTS_ENTRIES}" ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/slots-base ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/cpu-slots ${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest ${CMAKE_CURRENT_SOURCE_DIR}/manifests-test/autocommit ${CMAKE_BINARY_DIR}/athanor-cmdline)
# Programs in the form the system's have (cmake/CroiUser.cmake), and the floor variant that runs them.
include(${CMAKE_CURRENT_LIST_DIR}/programs.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/names.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/audio.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/gpu.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/tier1.cmake)
set(ATHANOR_DESKTOP_KERNEL ${ATHANOR_BOARD_ELF})
include(${CMAKE_CURRENT_LIST_DIR}/desktop-tests.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/run.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/everyday.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/programs-started.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/platform.cmake)
include(${CMAKE_CURRENT_LIST_DIR}/trace.cmake)

if(ATHANOR_QEMU AND EXISTS ${CROI_EDK2_DIR}/aarch64/QEMU_EFI-pflash.raw)
  # The handoff was read: the kernel says which platform it took (it falls back to QEMU virt's without a handoff).
  add_test(NAME athanor-uefi-boot
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot-uefi.sh --rsdp --bootfs ${ATHANOR_BOOTFS} ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4
                   "^athanor: 4 cores online" "^athanor: platform from the loader's handoff: uart .*, 4 cores listed"
                   "^athanor: free RAM [0-9]+ MiB in [0-9]+ ranges .*, kernel layout ok$"
                   "^athanor: frame table: [0-9]+ frames, [0-9]+ free, [0-9]+ reserved, table [0-9]+ bytes at 0x[0-9a-f]+, 256 frames taken, dirtied, freed, taken zeroed and freed, balanced$"
                   "^athanor: frame table: holds every free range of the handoff$" "^athanor: contiguous pool: 32768 frames at 0x[0-9a-f]+, 128 MiB$"
                   "^athanor: EL0 ABI test: 17 of 17 checks passed$"
                   "^athanor: EL0 address space: 7 of 7 checks passed$"
                   "^athanor: EL0 address space: kernel sees 0x0*abc and 0x0*777, untouched pages absent, read-only page 0x0*, 2 faults refused, 0 frames leaked$"
                   "^athanor: threads: 8 of 8 checks passed, preempted yes, 1 exits, 1 fault kill, 0 frames leaked$"
                   "^athanor: its at 0x0*8080000: a collection for each of [0-9]+ cores, device ids below [0-9]+, events 256$"
                   "^athanor: its: deviceid via IORT, [0-9]+ root complex mappings$"
                   "^athanor: userboot: athanor/userboot is [0-9]+ bytes, [0-9]+ segments, entry 0x0*2000010[0-9a-f]+$"
                   "^athanor: userboot runs in its own domain, loaded from bootfs$"
                   "^athanor: userboot: a fault became a call and its thread resumed at the recovery address$"
                   "^athanor: userboot: hello ran in a domain of its own and ended with 7$"
                   "^athanor: userboot: a Memory and a Signal hello made outlived it, and its doorbell.s last handle woke the bell with its gone bit$"
                   "^athanor: userboot: crash faulted and its domain was killed by its fault endpoint$"
                   "^athanor: floor: heap, mutex across threads, the counter and FP state across preemption work$"
                   "^athanor: userboot: floor ran and ended with 0$"
                   "^athanor: nodecat: attach, inline echo, a 1000-byte read through the session memory, and a refused range$"
                   "^athanor: echocall: calls, errors, a 40 KiB body both ways, a handle and a one-way request all came back right$"
                   "^athanor: userboot: generated IPC clients and servers talked across two domains$"
                   "^athanor: echocount: the first client's session had ended, only this one is attached$"
                   "^athanor: nodeget: walks, reads, a listing, an opened file with 32 KiB through the session memory, a node capability's own session, and a namespace with writes, create, remove, a watch's event, Memory, a service node, held reads at a stream and 300 sessions dropped$"
                   "^athanor: userboot: a Node client walked and read a served tree, and used a node capability$"
                   "^alpha: ok$"
                   "^beta: ok$"
                   "^athanor: conformance: [0-9]+ of [0-9]+ checks passed$"
                   "^athanor: smpstress: [0-9]+ of [0-9]+ checks passed$"
                   "^athanor: random: seeded from .+$"
                   "^athanor: hwprobe: random answered 32 bytes twice, and they differ$"
                   "^athanor: hwprobe: a derived lease.s end raised its holder.s signal, seen by a Wait_Set: quiescing, then clear$"
                   "^athanor: hwprobe: PORTS is unsupported: no I/O ports here$"
                   "^athanor: hwprobe: every ECAM bus up to the last is decoded: no window to refuse$"
                   "^athanor: hwprobe: edu.s interrupt came as a Line event twice, with its time, and one raised before the ack came after it$"
                   "^athanor: hwprobe: a Stream attached and detached two pages and listed their device addresses$"
                   "^athanor: hwprobe: contiguous memory: 5 aligned pages in one zeroed run, refused what the pool has not, and the run made again once let go$"
                   "^athanor: hwprobe: contiguous memory: two runs of 8100 pages held at once with one of 5 between, each whole and apart$"
                   "^athanor: hwprobe: STEER moved edu.s wired line from core [0-9]+ to core [0-9]+, where it was then taken$"
                   "^athanor: hwprobe: a Trap asked firmware for its version and was refused a reset and an off$" "^athanor: hwprobe: a resizable Memory was not shrunk while a Stream held its pages, and was after$"
                   "^athanor: hwprobe: edu.s MSI came twice as a message Line.s event, on core [0-9]+, where the kernel steered it$"
                   "^athanor: hwprobe: STEER moved edu.s MSI from core [0-9]+ to core [0-9]+, where it was then taken$"
                   "^athanor: hwprobe: edu.s MSI, masked in the device, raised nothing, and unmasked was taken once$"
                   "^athanor: hwprobe: a line, a window and a stream were each destroyed alone, and the line.s interrupt bound again$"
                   "^athanor: hwprobe: a lease derived with one vector bound one line, was refused a second, and gave the vector back when it ended$"
                   "^athanor: hwprobe: a window took a memory type and was divided, another type over it was refused, and its parts ended with it$"
                   "^athanor: hwprobe: a stream's reach: device addresses at its offset, memory made inside it, a page outside refused$"
                   "^athanor: hwprobe: uncached memory: zeroed, kept what was written, attached, and refused as a call's buffer$"
                   "^athanor: hwprobe: a call given a window's address as its buffer was refused, reading and writing, and a wait on it too$"
                   "^athanor: hwprobe: a mapped window was destroyed, and a touch of its page then faulted to the fault endpoint$"
                   "^athanor: hwprobe: the lease ended in order: quiescing, then severed, its line and stream revoked$"
                   "^athanor: hwprobe: the firmware tables, PCI configuration and a device's registers through leased windows$"
                   "^athanor: inputprobe: handed [1-9] functions: the root lease refused, their windows mint nothing, map nothing past their own pages$"
                   # pci(3): a driver is handed its device alone, every probe's grant is severed at its end; then the root lease is devmgr's (devmgr(8)), which starts a driver a device.
                   "^athanor: userboot: hardware: [0-9]+ probes handed their devices alone, each grant severed at its end; 1 probe held the root lease \\(hwprobe\\)$"
                   "^athanor: launcher: hardware: the root lease is devmgr's; the launcher holds [1-9] traps and no lease$"
                   "^devmgr: bound [1-9][0-9]* unanswered 0$" "^devmgr: the boot framebuffer's pages are write-combining$" "^devmgr: virtio-console-[0-9a-f:.]+ is dev/serial0$" "^devmgr: virtio-blk-[0-9a-f:.]+ is dev/sdF0$"
                   "^fs: /dev/sdF1/data: (made a volume|mounted the volume)$"
                   "^athanor: fbprobe: [0-9]+x[0-9]+, stride [0-9]+, (RGBX|BGRX)$"
                   "^athanor: fbprobe: the framebuffer took and kept four bands$"
                   "^athanor: pageuser: paged memory read back what its pager supplied$"
                   "^athanor: pageuser: resize grew, shrank and grew again$"
                   "^athanor: userboot: paged memory, resize and self-paging checked$"
                   "^athanor: userboot: debug stopped a thread, read and wrote its memory, and resumed it$"
                   "^athanor: gfxprobe: UICore drew a quad into a canvas$"
                   "^athanor: gfxprobe: the canvas is on the framebuffer$"
                   "^athanor: dispatchtest: two endpoints, a signal, a wake and a timer served on one thread$"
                   "^athanor: dispatchtest: 101 connections served: attached at the first call, handed over, ended with their clients$"
                   "^athanor: dispatchtest: memory its client could shrink or never supply was refused at the attach$"
                   "^athanor: dispatchtest: 200 memories mapped, 600 badge values live, a Memory told its size and flags\$"
                   "^athanor: inputprobe: QEMU Virtio Keyboard, QEMU Virtio Tablet \\(x [0-9]+..[0-9]+, y [0-9]+..[0-9]+\\)\$"
                   "^athanor: inputprobe: key 30 down and up, pointer at [0-9]+,[0-9]+, button down\$"
                   "^athanor: inputprobe: [2-9] devices on MSI-X lines, [1-9] took their interrupts on the cores they were steered to\$"
                   "^cpu: ready on /dev/serial0$"
                   "^cpu: command echo athanor-cpu-hi; cat /mnt/term/root/hello.txt; cat /svc/launcher/crash$"
                   "^cpu: the terminal's tree is attached$"
                   "^cpu: session ended$"
                   "^cpu: command $"
                   "^radharc: [0-9]+x[0-9]+ on the boot framebuffer, keys /dev/kbd, pointer /dev/mouse, .*$"
                   "^athanor: launcher: fs answers$"
                   "^athanor: launcher: windows answers$"
                   "^athanor-base-test-one$"
                   "^athanor-base-test-two$"
                   "athanor: plumbprobe: 17 of 17 checks passed$" "^note=zclient-held$" "^(zclient)?plumber: dd ended$" "^plumber: date ended$"
                   "^athanor: logprobe: 4 of 4 checks passed$" "^W> levels: passed at info$" "^W> levels-warn: passed at info$"
                   "^volume-app-ran$"
                   "^/data/bt/btcopy.txt$"
                   "^/data/bt/btmoved.txt$"
                   "^fs running restarts [0-9]+$"
                   "^athanor: launcher: crasher exited [0-9]+, restarted$"
                   "^athanor: launcher: crasher left failed: exited [0-9]+, 5 restarts within 30 seconds$"
                   "^athanor: desktop-test: ([0-9]+) of ([0-9]+) checks passed$"
                   "^athanor: userboot: a Node client attached to the status server and read through its session memory$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$"
                   # Userland on every core: each core QEMU was given ran a thread of the system's (N of N; the cores control in check-controls.sh boots with one).
                   "all:^athanor: userboot: threads ran on [0-9]+ of [0-9]+ cores$"
                   "^athanor: threads on 4 cores: 12 of 12 checks passed, 0 frames leaked$"
                   "^athanor:   exits 10, every core ran a thread: yes, timers armed at idle: 0$"
                   "^athanor: cmdline [0-9]+ bytes: \"(athanor.watchdog=[0-9]+ )?${ATHANOR_CMDLINE}\"$"
                   "^athanor: call statuses: [0-9]+ calls returned$"
                   "^athanor: launcher: boot [0-9]+ of the volume: crash records go to /data/crash, [0-9]+ from earlier boots$"
                   "^athanor: launcher: the first crash record of this boot is on /data$")
  # EN-12: the checks can fail. Without a handoff the kernel says so; this expects that line and must not get it.
  add_test(NAME athanor-uefi-boot-persist
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-persist.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4)
  set_tests_properties(athanor-uefi-boot-persist PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=60)
  # disk(1): partitions made, named and deleted beside another system's, over the link, on a disk the host made (vx disk).
  # fs passes over a disk that holds something it doesn't know, and doesn't write it.
  add_test(NAME athanor-uefi-boot-foreign
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-foreign.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-foreign PROPERTIES ENVIRONMENT "ATHANOR_BOOT_SECONDS=60")
  add_test(NAME athanor-uefi-boot-disk
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-disk.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-disk PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=60)
  add_test(NAME athanor-uefi-boot-fat
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-fat.sh ${ATHANOR_FAT_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-fat PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=60)
  add_test(NAME athanor-uefi-boot-power
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-power.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-power PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=60)
  add_test(NAME athanor-uefi-boot-time
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-time.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-time PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=60)
  add_test(NAME athanor-uefi-boot-entry
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-entry.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4 ${CROI_EFI_BOOT_NAME} ${VX})
  set_tests_properties(athanor-uefi-boot-entry PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=60)
  add_test(NAME athanor-uefi-boot-install
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-install.sh ${ATHANOR_INSTALL_ESP} ${ATHANOR_INSTALLED_ESP} ${CROI_EDK2_DIR} 4 ${VX} ${CROI_EFI_BOOT_NAME})
  set_tests_properties(athanor-uefi-boot-install PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=300)
  add_test(NAME athanor-uefi-boot-warm
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-warm.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4 ${VX} ${ATHANOR_BOARD_ELF} ${ATHANOR_BOOTFS} own)
  add_test(NAME athanor-uefi-boot-warm-link
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-warm.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4 ${VX} ${ATHANOR_BOARD_ELF} ${ATHANOR_BOOTFS} link)
  add_test(NAME athanor-uefi-boot-trace
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-trace.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX} arm64 ${ATHANOR_PLAIN_BOOTFS})
  add_test(NAME athanor-uefi-boot-router
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-router.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX} arm64)
  add_test(NAME athanor-uefi-boot-import
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-import.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX} arm64)
  add_test(NAME athanor-uefi-boot-notes
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-notes.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 ${VX} arm64)
  # Node's bulk ring (D103, design 02): ringtest, run through the cpu link, serves a tree on a thread and moves bytes through queue pairs.
  add_test(NAME athanor-uefi-boot-ring
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot-uefi.sh ${ATHANOR_PLAIN_ESP} ${CROI_EDK2_DIR} 4 "^athanor: ringtest: all [0-9]+ checks passed$")
  set_tests_properties(athanor-uefi-boot-ring PROPERTIES ENVIRONMENT "ATHANOR_BOOT_SECONDS=180;ATHANOR_VX=${VX};ATHANOR_LINK_ROOT=${CMAKE_CURRENT_SOURCE_DIR}/tests/link-fixture;ATHANOR_LINK_CMD=ringtest")
  add_test(NAME athanor-uefi-boot-stuck
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-stuck.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4)
  add_test(NAME athanor-uefi-boot-panic-record
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-panic-record.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4)
  add_test(NAME athanor-uefi-boot-panic
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-panic.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4)
  add_test(NAME athanor-uefi-boot-install-slots
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-slots.sh ${ATHANOR_SLOTS_ESP} ${CROI_EDK2_DIR} 4 ${VX} ${CROI_EFI_BOOT_NAME})
  set_tests_properties(athanor-uefi-boot-install-slots PROPERTIES ENVIRONMENT ATHANOR_BOOT_SECONDS=300)
  # A boot takes about 6 s on a quiet machine; the cap is generous. The control can only fail, so it waits less.
  set_tests_properties(athanor-uefi-boot PROPERTIES ENVIRONMENT "ATHANOR_MEMORY=8G;ATHANOR_BOOT_SECONDS=60;ATHANOR_VX=${VX};ATHANOR_LINK_ROOT=${CMAKE_CURRENT_SOURCE_DIR}/tests/link-fixture;ATHANOR_LINK_CMD=echo athanor-cpu-hi\\; cat /mnt/term/root/hello.txt\\; cat /svc/launcher/crash;ATHANOR_LINK_EXPECT=from-the-terminal;ATHANOR_LINK_ALSO=program=crasher;ATHANOR_LINK_INPUT=echo athanor-interactive-ok;ATHANOR_LINK_EXPECT2=athanor-interactive-ok")
  # What each call returned this boot, held against the table of what it can return (tools/check-call-statuses.sh).
  set_property(TEST athanor-uefi-boot APPEND PROPERTY ENVIRONMENT "ATHANOR_CALL_STATUSES=${CMAKE_CURRENT_SOURCE_DIR}/kernel/tests/call-statuses.txt")
  # The controls (a check that cannot pass must fail: wrong counts, a file that is not the bootfs, a platform the boot did not take) are replayed against
  # the console log that boot keeps, one boot for all of them (tools/check-controls.sh): a test of their own, after it.
  set(_boot_log ${CMAKE_BINARY_DIR}/athanor-uefi-boot.console.log)
  get_test_property(athanor-uefi-boot ENVIRONMENT _boot_environment)
  add_test(NAME athanor-uefi-boot-controls
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-controls.sh ${_boot_log} ${ATHANOR_BOARD_ELF} ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4)
  set_tests_properties(athanor-uefi-boot-controls PROPERTIES ENVIRONMENT "${_boot_environment}" FIXTURES_REQUIRED athanor-boot-log)
  # And the control that needs a boot of its own.
  add_test(NAME athanor-uefi-boot-cores COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-cores.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4)
  set_tests_properties(athanor-uefi-boot-cores PROPERTIES ENVIRONMENT "${_boot_environment}")
  set_property(TEST athanor-uefi-boot APPEND PROPERTY ENVIRONMENT "ATHANOR_KEEP_LOG=${_boot_log};ATHANOR_KEEP_BUILD=${_boot_log}.build")
  set_tests_properties(athanor-uefi-boot PROPERTIES FIXTURES_SETUP athanor-boot-log)
  # The second boot of the persist check reads the first boot's crash records over the cpu link.
  set_property(TEST athanor-uefi-boot-persist APPEND PROPERTY ENVIRONMENT "ATHANOR_VX=${VX}")
  # Longest first when ctest has no timings of its own (a new tree): these set a run's length when they start last.
  set_tests_properties(athanor-uefi-boot-warm athanor-uefi-boot-warm-link athanor-uefi-boot-install-slots athanor-uefi-boot-entry athanor-uefi-boot-install athanor-uefi-boot-power PROPERTIES COST 100)
  set_tests_properties(athanor-uefi-boot PROPERTIES COST 90)
  # The baseline (D51-D53): a CPU at it boots to the launcher, and the loader refuses one below it, naming what is missing.
  add_test(NAME athanor-uefi-boot-baseline
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot-uefi.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4 "^athanor: launcher: fs answers$")
  add_test(NAME athanor-uefi-boot-below-baseline
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot-uefi.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4 "baseline: no ")
  set_tests_properties(athanor-uefi-boot-baseline PROPERTIES ENVIRONMENT "ATHANOR_CPU=cortex-a76;ATHANOR_BOOT_SECONDS=60")
  set_tests_properties(athanor-uefi-boot-below-baseline PROPERTIES ENVIRONMENT "ATHANOR_CPU=cortex-a72;ATHANOR_BOOT_SECONDS=60")
  # Reboot: the launcher ends its services and asks firmware to reset through a Trap; QEMU (-no-reboot) must then end by itself.
  add_test(NAME athanor-uefi-boot-reboot
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot-uefi.sh ${ATHANOR_REBOOT_ESP} ${CROI_EDK2_DIR} 4 "^athanor: desktop-test: [0-9]+ of [0-9]+ checks passed, [0-9]+ skipped: no keys or pointer$" "athanor: launcher: rebooting$")
  set_tests_properties(athanor-uefi-boot-reboot PROPERTIES ENVIRONMENT "ATHANOR_EXPECT_EXIT=1;ATHANOR_NO_INPUT=1;ATHANOR_SCREEN=1920x1080;ATHANOR_BOOT_SECONDS=150")
  # A machine without QEMU's devices, as the boards are (booted from NVMe; no edu, no virtio disk, input or console): each probe of a device says
  # it skipped, the NVMe disks are read-only and hold what they held, and the reboot image still reaches the launcher's reboot.
  add_test(NAME athanor-uefi-boot-novirtio
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-novirtio.sh ${ATHANOR_REBOOT_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-novirtio PROPERTIES ENVIRONMENT "ATHANOR_BOOT_SECONDS=150")
  # Apps: the shell apps' windows are drawn.
  add_test(NAME athanor-uefi-boot-apps
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-boot-uefi.sh ${ATHANOR_APPS_ESP} ${CROI_EDK2_DIR} 4 "^terminal: ready$" "^tracker: opened papers at [0-9]+ [0-9]+$" "^tracker: query Queries/Find [1-9][0-9]* matches$" "^tracker: routed papers/a\\.md$" "^athanor: apps-test: [0-9]+ checks passed$")
  set_tests_properties(athanor-uefi-boot-apps PROPERTIES ENVIRONMENT "ATHANOR_BOOT_SECONDS=60;ATHANOR_VX=${VX};ATHANOR_LINK_ROOT=${CMAKE_CURRENT_SOURCE_DIR}/tests/link-fixture;ATHANOR_LINK_CMD=start about")
endif()

# The link's check for self-tests must be able to fail: a debug kernel holds them.
if(CROI_DEBUG)
  add_test(NAME athanor-selftests-control
           COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DIMAGE=${ATHANOR_BOARD_ELF} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoSelfTests.cmake)
  set_tests_properties(athanor-selftests-control PROPERTIES PASS_REGULAR_EXPRESSION "holds self-tests: ")
endif()

# The release build (D209, the -release presets): the kernel without the self-tests, and the one boot its tree judges.
if(NOT CROI_DEBUG)
  add_custom_target(esp-release ALL DEPENDS athanor-esp)
  add_test(NAME boot-release
           COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/tools/check-release.sh ${ATHANOR_ESP} ${CROI_EDK2_DIR} 4)
  set_tests_properties(boot-release PROPERTIES ENVIRONMENT "ATHANOR_BOOT_SECONDS=100" TIMEOUT 150)
endif()

include(${CMAKE_CURRENT_LIST_DIR}/stamp.cmake)
