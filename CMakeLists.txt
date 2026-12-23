cmake_minimum_required(VERSION 3.29)

if(NOT CMAKE_TOOLCHAIN_FILE)
  message(FATAL_ERROR "Configure with a preset, e.g. `cmake --preset amd64`")
endif()

project(vectraos LANGUAGES C ASM Swift)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# The one build switch (D209): detail records, pacing and, from slice 9, the
# tests. The -release presets turn it off; a release is the same optimised
# build less what is behind it. Swift sees -D CROI_DEBUG, C -DCROI_DEBUG.
option(CROI_DEBUG "Build the debug code (D209)" ON)
set(CROI_DEBUG_SWIFT)
if(CROI_DEBUG)
  set(CROI_DEBUG_SWIFT -D CROI_DEBUG)
  add_compile_definitions(CROI_DEBUG)
endif()

# vx (Package.swift, SwiftPM) runs the build steps (elf2efi, mkbootfs).
# Every build asks SwiftPM for it, which is a
# no-op when it is current; steps that use it rerun only when it changed.
find_program(CROI_SWIFT swift REQUIRED)
set(VX ${CMAKE_SOURCE_DIR}/.build/debug/vx)
add_custom_target(vx
  COMMAND ${CROI_SWIFT} build --product vx
  # @IPCLibrary's plugin (IPCMacros), for the user programs that expand it
  # (croi_user_sys, croi_user_program IPC): building IPC builds it.
  COMMAND ${CROI_SWIFT} build --target IPC
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR}
  BYPRODUCTS ${VX} ${CMAKE_SOURCE_DIR}/.build/debug/IPCMacros
  COMMENT "Building vx and IPCMacros (SwiftPM)")
set(CROI_IPC_PLUGIN ${CMAKE_SOURCE_DIR}/.build/debug/IPCMacros)

# Homebrew's QEMU: its flat images in qemu.sh's layout, looked at in every
# configure, since an upgrade of QEMU may have moved them.
if((NOT DEFINED CROI_EDK2_DIR AND NOT EXISTS /usr/share/edk2)
   OR "${CROI_EDK2_DIR}" STREQUAL "${CMAKE_BINARY_DIR}/edk2")
  include(cmake/Edk2.cmake)
endif()
set(CROI_EDK2_DIR /usr/share/edk2 CACHE PATH "edk2 firmware images for QEMU")

# Common ld.lld flags: static PIE, nothing implicit, unused sections dropped.
set(CROI_LINK_FLAGS
  -static -pie --no-dynamic-linker -ztext -znoexecstack
  -zmax-page-size=4096 -zseparate-loadable-segments
  --gc-sections --orphan-handling=error --build-id=sha1)

# The loader (boot/Loader/AthanorProfile.swift) and the libraries it links, then the kernel, the programs and their images.
include(cmake/CroiImage.cmake)
foreach(_lib rt handoff fmt pagetables acpi fdt dtacpi bootentry bootslot elf)
  add_subdirectory(lib/${_lib})
endforeach()
add_subdirectory(boot)
enable_testing()
add_subdirectory(kernel-athanor)
