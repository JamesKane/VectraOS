# The programs variant: programstest, which starts programs that start others, end and fault, and asks the launcher of them. Included by
# both arches' files after programs.cmake.
croi_user_program(${_programs}/programstest PIE SYS IPC SWIFT ${_suites}/ProgramsTest.swift ${_suites}/ProgramsSuite.swift ${_suites}/Check.swift)
set(ATHANOR_PROGRAMS_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_PROGRAMS_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_PROGRAMS_ENTRIES bin/programstest=${_programs}/programstest etc/manifests/programstest.manifest=${_manifests}/programstest)
athanor_variant(programs ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_PROGRAMS_ENTRIES}" ${_programs}/programstest ${_manifests}/programstest)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-programs
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_PROGRAMS_ESP} ${CROI_EDK2_DIR} 4
                   "^athanor: launcher: programstest faulted: (unmapped|protection) at 0x10, pc 0x[0-9a-f]+$" "^swift: programs passed$"
                   "^athanor: launcher: programstest ended with 0$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-programs PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()
