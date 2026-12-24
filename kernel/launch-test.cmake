# The launch variant: devmgr, its drivers, fs, bootfs and launch-test alone, over a disk booted twice (tools/check-launch.sh); and the locked
# variant, the same with a cpu link, over an encrypted volume (tools/check-locked.sh). Included by programs.cmake.
set(_native ${PROJECT_SOURCE_DIR}/system/launch/tests/native)
croi_user_program(${_programs}/launch-test PIE SYS IPC SWIFT ${_native}/AppsTest.swift ${_native}/Apps.swift ${_suites}/Check.swift)
croi_user_program(${_programs}/launch-app PIE SYS IPC SWIFT ${_native}/App.swift)
# minimal-hot and three images of its frame (hotreload(2)): two of one state, one of another.
set(_hot ${PROJECT_SOURCE_DIR}/sdk/examples/minimal/hot)
croi_user_program(${_programs}/minimal-hot PIE SYS IPC EXPORT_DYNAMIC SWIFT ${_hot}/Main.swift)
croi_user_library(${_programs}/libminimalframe.so SYS IPC ONONE SWIFT ${_hot}/Frame.swift)
croi_user_library(${_programs}/libminimalframe2.so SYS IPC ONONE SWIFT ${_hot}/Frame.swift DEFINES HOT_V2)
croi_user_library(${_programs}/libminimalframe3.so SYS IPC ONONE SWIFT ${_hot}/Frame.swift DEFINES HOT_LAYOUT2)
set(ATHANOR_LAUNCH_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_LAUNCH_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_LAUNCH_ENTRIES ${_device_manifests} bin/launch-test=${_programs}/launch-test bin/launch-app=${_programs}/launch-app
     bin/minimal-hot=${_programs}/minimal-hot etc/manifests/launch-test.manifest=${_manifests}/launch-test)
foreach(_l libminimalframe libminimalframe2 libminimalframe3)
  list(APPEND ATHANOR_LAUNCH_ENTRIES lib/${_l}.so=${_programs}/${_l}.so)
endforeach()
foreach(_m fs bootfs)
  list(APPEND ATHANOR_LAUNCH_ENTRIES etc/manifests/${_m}.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/${_m})
endforeach()
set(_launch_files ${_programs}/launch-test ${_programs}/launch-app ${_programs}/minimal-hot ${_programs}/libminimalframe.so
    ${_programs}/libminimalframe2.so ${_programs}/libminimalframe3.so ${_manifests}/launch-test)
athanor_variant(launch ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_LAUNCH_ENTRIES}" ${_launch_files})
set(ATHANOR_LOCKED_ENTRIES ${ATHANOR_LAUNCH_ENTRIES} etc/manifests/cpu.manifest=${_manifests}/cpu-locked)
athanor_variant(locked ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_LOCKED_ENTRIES}" ${_launch_files} ${_manifests}/cpu-locked)
# The encrypt variant: the same, its fs told to encrypt the volume it makes, and nothing else that uses it (tools/check-encrypt.sh).
set(ATHANOR_ENCRYPT_ENTRIES ${ATHANOR_LOCKED_ENTRIES})
list(FILTER ATHANOR_ENCRYPT_ENTRIES EXCLUDE REGEX "^etc/manifests/(fs|launch-test)[.]manifest=")
list(APPEND ATHANOR_ENCRYPT_ENTRIES etc/manifests/fs.manifest=${_manifests}/fs-encrypt)
athanor_variant(encrypt ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_ENCRYPT_ENTRIES}" ${_launch_files} ${_manifests}/cpu-locked ${_manifests}/fs-encrypt)
# The same fs under the desktop's services: Radharc asks for the new volume's passphrase.
set(ATHANOR_ENCRYPTDESK_ENTRIES ${ATHANOR_PLAIN_ENTRIES})
list(FILTER ATHANOR_ENCRYPTDESK_ENTRIES EXCLUDE REGEX "^etc/manifests/fs[.]manifest=")
list(APPEND ATHANOR_ENCRYPTDESK_ENTRIES etc/manifests/fs.manifest=${_manifests}/fs-encrypt)
athanor_variant(encryptdesk ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_ENCRYPTDESK_ENTRIES}" ${_manifests}/fs-encrypt)
# The launchercrash variant: a program that reads memory nobody mapped in the launcher's place. userboot says what faulted and resets the machine: nobody else hears.
set(ATHANOR_LAUNCHERCRASH_ENTRIES ${ATHANOR_PLAIN_ENTRIES})
list(FILTER ATHANOR_LAUNCHERCRASH_ENTRIES EXCLUDE REGEX "^athanor/launcher=")
list(APPEND ATHANOR_LAUNCHERCRASH_ENTRIES athanor/launcher=${CMAKE_BINARY_DIR}/athanor-crash.elf)
athanor_variant(launchercrash ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_LAUNCHERCRASH_ENTRIES}")
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-launchercrash
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_LAUNCHERCRASH_ESP} ${CROI_EDK2_DIR} 4
                   "^athanor: userboot: athanor/launcher faulted: unmapped at 0x2800000000, pc 0x[0-9a-f]+, syndrome 0x[0-9a-f]+; called from "
                   "^athanor: userboot: the launcher can't go on: resetting the machine, which stops its devices$"
                   "^athanor: userboot: a GPU's firmware may still be running after the reset: turn the power off before the next system starts$")
  set_tests_properties(athanor-uefi-boot-launchercrash PROPERTIES ENVIRONMENT "ATHANOR_EXPECT_EXIT=1;ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_VX=${VX}")
  foreach(_v launch locked encrypt)
    string(TOUPPER ${_v} _upper)
    add_test(NAME athanor-uefi-boot-${_v}
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-${_v}.sh ${ATHANOR_${_upper}_ESP} ${CROI_EDK2_DIR} 4 ${ATHANOR_PLAIN_ESP} ${ATHANOR_ENCRYPTDESK_ESP})
    set_tests_properties(athanor-uefi-boot-${_v} PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_VX=${VX}")
  endforeach()
endif()
