# The programs variant: programstest, which starts programs that start others, end and fault, and asks the launcher of them;
# and inputtest, which is the driver and the reader of the keyboard's and the pointer's services. Included by
# both arches' files after programs.cmake.
croi_user_program(${_programs}/programstest PIE SYS IPC SWIFT ${_suites}/ProgramsTest.swift ${_suites}/ProgramsSuite.swift ${_suites}/Check.swift)
croi_user_program(${_programs}/inputtest PIE SYS IPC SWIFT ${_suites}/InputTest.swift ${_suites}/Check.swift)
set(ATHANOR_PROGRAMS_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_PROGRAMS_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_PROGRAMS_ENTRIES bin/programstest=${_programs}/programstest etc/manifests/programstest.manifest=${_manifests}/programstest
     bin/inputtest=${_programs}/inputtest etc/manifests/inputtest.manifest=${_manifests}/inputtest
     etc/manifests/kbdfs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/kbdfs etc/manifests/mouse.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/mouse)
athanor_variant(programs ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_PROGRAMS_ENTRIES}" ${_programs}/programstest ${_manifests}/programstest
                ${_programs}/inputtest ${_manifests}/inputtest)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-programs
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_PROGRAMS_ESP} ${CROI_EDK2_DIR} 4
                   "^athanor: launcher: programstest faulted: (unmapped|protection) at 0x10, pc 0x[0-9a-f]+$" "^swift: programs passed$"
                   "^athanor: launcher: programstest ended with 0$" "^swift: input passed$" "^athanor: launcher: inputtest ended with 0$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-programs PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()

# The crash variant: rc running a script that starts programs which crash (crash-victim(8)) and one that is killed.
set(_crash_script ${PROJECT_SOURCE_DIR}/user/test/rc/crash.rc)
set(ATHANOR_CRASH_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_CRASH_ENTRIES EXCLUDE REGEX "^etc/manifests/|^etc/rc/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_CRASH_ENTRIES bin/t-cat=${_programs}/rctools bin/t-wait=${_programs}/rctools
     bin/crash-victim=${_programs}/crash-victim etc/rc/crash=${_crash_script}
     etc/manifests/bootfs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/bootfs etc/manifests/crash-test.manifest=${_manifests}/crash-test)
athanor_variant(crash ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_CRASH_ENTRIES}" ${_programs}/rc ${_programs}/rctools ${_programs}/crash-victim ${_crash_script}
                ${_manifests}/crash-test)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-crash
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_CRASH_ESP} ${CROI_EDK2_DIR} 4
                   "^athanor: launcher: crash-victim faulted: (unmapped|protection) at 0x10, pc 0x[0-9a-f]+$" "^crash-test: passed$"
                   "^athanor: out of memory: no frame of [0-9]+ is free for domain [0-9]+$" "^athanor: launcher: crash-victim faulted: out of memory at 0x[0-9a-f]+, "
                   "^athanor: launcher: crash-test ended with 0$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-crash PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=60")
endif()
