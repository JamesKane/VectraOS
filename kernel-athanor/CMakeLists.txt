# The Athanor kernel (docs/athanor-rework-scope.md), built beside croi's kernel/ when
# -DCROI_KERNEL=athanor. Lifted from ../Athanor-workspace (IMPORTS.tsv): one Embedded Swift
# module plus assembly, built by tools/build-kernel.sh with this build's toolchain. It runs
# on QEMU virt (AArch64) through `-kernel`; the loader's handoff comes later (phase 1).
if(NOT CROI_ARCH STREQUAL "arm64")
  message(FATAL_ERROR "CROI_KERNEL=athanor builds for arm64 only (Athanor has no other arch yet)")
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
