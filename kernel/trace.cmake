# The tracing variant: trace-test, which records its trace points and a second program's, checked on the host too. Included by both arches'
# files after programs.cmake.
croi_user_program(${_programs}/trace-test PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/system/trace/tests/native/Main.swift)
set(ATHANOR_TRACING_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_TRACING_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_TRACING_ENTRIES bin/trace-test=${_programs}/trace-test etc/manifests/trace-test.manifest=${_manifests}/trace-test)
athanor_variant(tracing ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_TRACING_ENTRIES}" ${_programs}/trace-test ${_manifests}/trace-test)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-trace-collect
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-trace-collect.sh ${ATHANOR_TRACING_ESP} ${CROI_EDK2_DIR} 4 ${VX})
  set_tests_properties(athanor-uefi-boot-trace-collect PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()
