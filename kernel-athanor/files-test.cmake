# The files variant: devmgr, its drivers, fs and fstest alone, over a blank disk booted twice (tools/check-files.sh). Included by programs.cmake.
croi_user_program(${_programs}/fstest PIE SYS IPC SWIFT ${_suites}/FsTest.swift ${_suites}/FsSuite.swift ${_suites}/Check.swift)
set(ATHANOR_FILES_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_FILES_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_FILES_ENTRIES ${_device_manifests} etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs
     bin/fstest=${_programs}/fstest etc/manifests/fstest.manifest=${_manifests}/fstest)
athanor_variant(files ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_FILES_ENTRIES}" ${_programs}/fstest ${_manifests}/fstest)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-files COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-files.sh ${ATHANOR_FILES_ESP} ${CROI_EDK2_DIR} 4)
  set_tests_properties(athanor-uefi-boot-files PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()
