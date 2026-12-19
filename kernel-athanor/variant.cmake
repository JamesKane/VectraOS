# A boot variant of the tests: its own bootfs (the base entries with what the test changes or adds) on an ESP of its own, `esp-athanor-NAME`.
#   athanor_variant(NAME KERNEL-ELF "ENTRIES" [EXTRA-FILES...])    sets ATHANOR_NAME_ESP (upper case) in the caller's scope
function(athanor_variant name kernel entries)
  string(TOUPPER ${name} upper)
  set(bootfs ${CMAKE_BINARY_DIR}/athanor-${name}-bootfs.img)
  add_custom_command(OUTPUT ${bootfs}
    COMMAND ${VX} mkbootfs ${bootfs} ${entries}
    DEPENDS vx ${VX} ${kernel} ${ATHANOR_USER_ELFS} ${_athanor_manifests} ${ARGN}
    COMMENT "Making the Athanor ${name}-test bootfs")
  set(esp ${CMAKE_BINARY_DIR}/esp-athanor-${name})
  add_custom_target(athanor-${name}-esp ALL
    COMMAND ${CMAKE_COMMAND} -E make_directory ${esp}/EFI/BOOT ${esp}/croi
    COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${esp}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${kernel} ${esp}/croi/kernel.elf
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${bootfs} ${esp}/croi/bootfs.img
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/athanor-cmdline ${esp}/croi/cmdline
    DEPENDS loader-efi ${kernel} ${bootfs})
  set(ATHANOR_${upper}_ESP ${esp} PARENT_SCOPE)
endfunction()
