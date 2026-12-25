# The everyday image, the Orange Pi 6 Plus's: the desktop a person uses, on the hardware there: run.cmake's services and apps with the cpu server, and
# the Mali GPU with its firmware, linlon and dptx. It has no test programs and doesn't end by itself. Its /data is on a disk in memory: it writes no disk, and
# nothing is kept over a restart. It is made when asked for (`athanor-everyday-esp`), for this machine's terminal key. arm64's alone. Included after run.cmake and gpu.cmake, whose lists it uses.
set(_e ${CMAKE_BINARY_DIR}/everyday)
set(_everyday ${_node_entries} ${_icon_entries})
list(FILTER _everyday EXCLUDE REGEX "^(bin/(desktop-test|log-test|wedge|ringtest|drive)|etc/rc/base-test|etc/drivers|etc/manifests/fs\\.manifest)=")
set(_everyday_files ${_node_files})
foreach(_m about/about guide/guide inspector/inspector notices/notices tracker/tracker deskbar/deskbar terminal/terminal
        preferences/prefs-appearance preferences/prefs-deskbar preferences/prefs-grants preferences/prefs-keyboard preferences/prefs-mouse)
  get_filename_component(_name ${_m} NAME)
  list(APPEND _everyday etc/manifests/${_name}.manifest=${_repo}/shell/${_m}.manifest)
  list(APPEND _everyday_files ${_repo}/shell/${_m}.manifest)
endforeach()
list(APPEND _everyday bin/mali=${_programs}/mali ${_blob_entry})
list(APPEND _everyday_files ${_programs}/mali ${_programs}/linlon ${_programs}/dptx ${_blob})
include(${CMAKE_CURRENT_LIST_DIR}/everyday-apps.cmake)

add_custom_command(OUTPUT ${_e}/release
  COMMAND ${CMAKE_COMMAND} -DOUT=${_e}/release -DSRC=${_repo} -DARCH=arm64 "-DMACHINE=Orange Pi 6 Plus" -P ${_repo}/cmake/WriteRelease.cmake
  DEPENDS ${_repo}/cmake/WriteRelease.cmake ${_head_log}
  COMMENT "Writing the everyday image's etc/release")
list(APPEND _everyday etc/release=${_e}/release)
list(APPEND _everyday_files ${_e}/release)
# The key of this machine's terminal, which the cpu server answers, and the node's own, the same at every boot though no volume keeps it.
add_custom_command(OUTPUT ${_e}/keys/terminal ${_e}/keys/node.keys ${_e}/keys/node.pub
  COMMAND ${VX} cpu-keys ${_e}/keys
  DEPENDS vx
  COMMENT "Writing the everyday image's keys")
# A debug kernel whose userboot doesn't start would run its harness, which resets the board's disk controllers (volume.cmake).
file(CONFIGURE OUTPUT ${_e}/cmdline CONTENT "athanor.selftest=0\n")

set(_memory bin/ramdisk=${_programs}/ramdisk etc/manifests/ramdisk.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/ramdisk
    etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-memory etc/drivers=${_dptx_index})
set(_memory_files ${_programs}/ramdisk ${_dptx_index})

set(ATHANOR_VARIANT_ALL "")
set(ATHANOR_EVERYDAY_CMDLINE ${_e}/cmdline)
athanor_variant(everyday ${ATHANOR_KERNEL_IMAGE}
                "${_everyday};${_memory};lib/cpu/terminal=${_e}/keys/terminal;lib/factotum/keys=${_e}/keys/node.keys"
                ${_everyday_files} ${_memory_files} ${_e}/keys/terminal ${_e}/keys/node.keys)
# The same for a run that nobody attends: the idle desktop's memory is read once, and the machine reboots (desktop-memory(8)).
croi_user_program(${_programs}/desktop-memory PIE SYS IPC SWIFT ${_repo}/user/test/swift/DesktopMemory.swift ${_repo}/user/test/swift/BoardGPU.swift
  ${_repo}/drivers/gpu/mali/lib/Farewell.swift)
set(_desktopmemory bin/desktop-memory=${_programs}/desktop-memory
    etc/manifests/desktop-memory.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/desktop-memory)
set(ATHANOR_DESKTOPMEMORY_CMDLINE ${_e}/cmdline)
athanor_variant(desktopmemory ${ATHANOR_KERNEL_IMAGE}
                "${_everyday};${_memory};${_desktopmemory};lib/cpu/terminal=${_e}/keys/terminal;lib/factotum/keys=${_e}/keys/node.keys"
                ${_everyday_files} ${_memory_files} ${_programs}/desktop-memory ${CMAKE_CURRENT_LIST_DIR}/manifests-test/desktop-memory
                ${_e}/keys/terminal ${_e}/keys/node.keys)
if(NOT _blob)
  add_custom_command(TARGET athanor-everyday-esp POST_BUILD COMMAND ${CMAKE_COMMAND} -E echo "** everyday: ${ATHANOR_NO_FIRMWARE}" VERBATIM)
endif()
# The same with the board's volume at /data: its drivers may write that one partition (records/nvme-volume). Off, so that no tree makes it
# unasked: made by `athanor-everydayvolume-esp` where the option is on. Its fs makes no volume, and what the desktop keeps is kept there.
option(ATHANOR_EVERYDAY_VOLUME "Make the everyday image that writes the board's volume" OFF)
if(ATHANOR_EVERYDAY_VOLUME)
  # Every driver of the everyday image; only nvme's record is another.
  set(_records ${_record_files})
  list(FILTER _records EXCLUDE REGEX "block/nvme/driver.manifest$")
  list(APPEND _records ${CMAKE_CURRENT_LIST_DIR}/records/nvme-volume ${_repo}/drivers/gpu/mali/driver.manifest
      ${_repo}/drivers/display/linlon/driver.manifest ${_repo}/drivers/display/dptx/driver.manifest)
  add_custom_command(OUTPUT ${_e}/drivers-write-partition
    COMMAND ${CMAKE_COMMAND} -E cat ${_records} > ${_e}/drivers-write-partition
    DEPENDS ${_records})
  set(ATHANOR_EVERYDAYVOLUME_CMDLINE ${_e}/cmdline)
  athanor_variant(everydayvolume ${ATHANOR_KERNEL_IMAGE}
                  "${_everyday};etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume;etc/drivers=${_e}/drivers-write-partition;lib/cpu/terminal=${_e}/keys/terminal;lib/factotum/keys=${_s}/factotum/keys"
                  ${_everyday_files} ${_e}/drivers-write-partition ${_e}/keys/terminal)
endif()
set(ATHANOR_VARIANT_ALL ALL)

# The everyday image with a test's keys, used over its cpu server and restarted: no GPU, engine or board is in QEMU, so their drivers aren't started.
if(CROI_DEBUG AND ATHANOR_QEMU)
  set(ATHANOR_EVERYDAYTEST_CMDLINE ${_e}/cmdline)
  athanor_variant(everydaytest ${ATHANOR_KERNEL_IMAGE}
                  "${_everyday};${_memory};lib/cpu/terminal=${_s}/cpu/tests/terminal.pub;lib/factotum/keys=${_s}/cpu/tests/node.keys"
                  ${_everyday_files} ${_memory_files} ${_s}/cpu/tests/terminal.pub ${_s}/cpu/tests/node.keys)
  add_test(NAME athanor-uefi-boot-everyday
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-everyday.sh ${ATHANOR_EVERYDAYTEST_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-everyday PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=240;ATHANOR_GPU=2d;ATHANOR_SOUND=hda;ATHANOR_EVERYDAY_APPS=${_everyday_apps}")
  # The board's image as it is: QEMU has no Mali, so its figure is the desktop's composed on the CPU.
  add_test(NAME athanor-uefi-boot-desktopmemory
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_DESKTOPMEMORY_ESP} ${CROI_EDK2_DIR} 4
                   "^desktop-memory: a reading takes " "^budget name=desktop.rss value=[1-9][0-9]* unit=bytes limit=268435456$" "^desktop-memory: passed$"
                   "^athanor: launcher: rebooting$")
  set_tests_properties(athanor-uefi-boot-desktopmemory PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=120;ATHANOR_GPU=2d;ATHANOR_EXPECT_EXIT=1")
endif()
