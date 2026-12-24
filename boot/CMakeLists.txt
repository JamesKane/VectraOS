# UEFI loader: linked as an ELF static PIE at 0x1000, then converted to PE32+.

add_library(loader-swift OBJECT
  Loader/Acpi.swift
  Loader/AthanorProfile.swift
  Loader/Baseline.swift
  Loader/BoardEeprom.swift
  Loader/BootEntryRequest.swift
  Loader/BootVolume.swift
  Loader/Console.swift
  Loader/Devicetree.swift
  Loader/Firmware.swift
  Loader/LoaderError.swift
  Loader/Main.swift
  Loader/MemoryMap.swift
  Loader/Physical.swift
  Loader/Slots.swift)
set_target_properties(loader-swift PROPERTIES Swift_MODULE_NAME Loader)
target_include_directories(loader-swift PRIVATE include)
target_link_libraries(loader-swift PRIVATE croi-fmt croi-handoff croi-elf croi-acpi croi-fdt croi-dtacpi croi-bootentry croi-bootslot croi-kernelplace)

add_executable(loader entry.c arch/${CROI_ARCH}/enter.S arch/${CROI_ARCH}/enter_flat.S)
target_include_directories(loader PRIVATE include)
target_link_libraries(loader PRIVATE loader-swift croi-rt)
set_target_properties(loader PROPERTIES OUTPUT_NAME loader.elf)
croi_image(loader ENTRY efi_main BASE 0x1000)

set(_efi ${CMAKE_CURRENT_BINARY_DIR}/loader.efi)
add_custom_command(OUTPUT ${_efi}
  COMMAND ${VX} elf2efi $<TARGET_FILE:loader> ${_efi}
  DEPENDS loader vx ${VX}
  COMMENT "Converting loader to PE32+")
add_custom_target(loader-efi ALL DEPENDS ${_efi})
set_target_properties(loader-efi PROPERTIES CROI_EFI_FILE ${_efi})
