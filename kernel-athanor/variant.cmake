# A boot variant of the tests: its own bootfs (the base entries with what the test changes or adds) on an ESP of its own, `esp-athanor-NAME`.
#   athanor_variant(NAME KERNEL-ELF "ENTRIES" [EXTRA-FILES...])    sets ATHANOR_NAME_ESP (upper case) in the caller's scope
#
# An image is given no writer of NVMe disks: the build of the nvme driver that may write the scratch disk (programs/nvme-scratch) is the
# `scratch` variant's alone, and an image that boards boot is never made with it.
function(athanor_writes_no_nvme name entries)
  if("${entries}" MATCHES "nvme-scratch")
    message(FATAL_ERROR "the ${name} image holds the nvme driver that writes: only the scratch variant may (drivers/block/nvme/Scratch.swift)")
  endif()
endfunction()

# ALL: a plain build makes the image; empty (run.cmake), it is made when asked for.
set(ATHANOR_VARIANT_ALL ALL)
function(athanor_variant name kernel entries)
  if(NOT name STREQUAL "scratch")
    athanor_writes_no_nvme(${name} "${entries};${ARGN}")
  endif()
  string(TOUPPER ${name} upper)
  set(bootfs ${CMAKE_BINARY_DIR}/athanor-${name}-bootfs.img)
  add_custom_command(OUTPUT ${bootfs}
    COMMAND ${VX} mkbootfs ${bootfs} ${entries}
    DEPENDS vx ${VX} ${kernel} ${ATHANOR_USER_ELFS} ${_athanor_manifests} ${ARGN}
    COMMENT "Making the Athanor ${name}-test bootfs")
  set(esp ${CMAKE_BINARY_DIR}/esp-athanor-${name})
  add_custom_target(athanor-${name}-esp ${ATHANOR_VARIANT_ALL}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${esp}/EFI/BOOT ${esp}/croi
    COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${esp}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${kernel} ${esp}/croi/kernel.elf
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${bootfs} ${esp}/croi/bootfs.img
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/athanor-cmdline ${esp}/croi/cmdline
    DEPENDS loader-efi ${kernel} ${bootfs})
  set(ATHANOR_${upper}_ESP ${esp} PARENT_SCOPE)
endfunction()
