# The platform variant (arm64's alone: QEMU's q35 has no such device): devmgr with a driver for an ACPI device that has registers, an interrupt and
# DMA, drivers/test/mmio-rng, and the test that crashes it. Included after programs.cmake, whose variables it uses.
if(CROI_ARCH STREQUAL "arm64")
  croi_user_program(${_programs}/mmio-rng PIE SYS IPC SWIFT ${_repo}/drivers/test/mmio-rng/Main.swift)
  croi_user_program(${_programs}/platformtest PIE SYS IPC SWIFT ${_suites}/PlatformTest.swift ${_suites}/Check.swift)
  set(_platform_index ${CMAKE_BINARY_DIR}/athanor-drivers-platform)
  add_custom_command(OUTPUT ${_platform_index}
    COMMAND ${CMAKE_COMMAND} -E cat ${_drivers_index} ${_repo}/drivers/test/mmio-rng/driver.manifest ${_manifests}/mmio-rng-firmware > ${_platform_index}
    DEPENDS ${_drivers_index} ${_repo}/drivers/test/mmio-rng/driver.manifest ${_manifests}/mmio-rng-firmware)
  set(ATHANOR_PLATFORM_ENTRIES ${ATHANOR_DRIVER_ENTRIES})
  list(FILTER ATHANOR_PLATFORM_ENTRIES EXCLUDE REGEX "^etc/drivers=|devicetest")
  list(APPEND ATHANOR_PLATFORM_ENTRIES etc/drivers=${_platform_index} bin/mmio-rng=${_programs}/mmio-rng
       lib/firmware/test/mmio-rng.bin=${_manifests}/mmio-rng.bin bin/platformtest=${_programs}/platformtest
       etc/manifests/platformtest.manifest=${_manifests}/platformtest)
  # The passedover variant: the same with every image's devmgr manifest, over which a warm boot is asked for and refused.
  set(ATHANOR_PASSEDOVER_ENTRIES ${ATHANOR_PLATFORM_ENTRIES})
  file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-passedover-cmdline CONTENT "${ATHANOR_CMDLINE} platformtest.step=warm\n")
  set(ATHANOR_PASSEDOVER_CMDLINE ${CMAKE_BINARY_DIR}/athanor-passedover-cmdline)
  list(TRANSFORM ATHANOR_PLATFORM_ENTRIES REPLACE "^etc/manifests/devmgr[.]manifest=.*" "etc/manifests/devmgr.manifest=${_manifests}/devmgr-platform")
  athanor_variant(platform ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_PLATFORM_ENTRIES}" ${_platform_index} ${_programs}/mmio-rng ${_programs}/platformtest
                  ${_manifests}/platformtest ${_manifests}/mmio-rng.bin ${_manifests}/devmgr-platform)
  athanor_variant(passedover ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_PASSEDOVER_ENTRIES}" ${_platform_index} ${_programs}/mmio-rng ${_programs}/platformtest
                  ${_manifests}/platformtest ${_manifests}/mmio-rng.bin)
  if(ATHANOR_QEMU)
    add_test(NAME athanor-uefi-boot-platform
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_PLATFORM_ESP} ${CROI_EDK2_DIR} 4
                     "^mmio-rng: ready$" "^devmgr: mmio-rng-acpi-_SB_.VR00: ended; the memory its device may use is kept until its next host is ready$"
                     "^devmgr: mmio-rng-acpi-_SB_.VR00: ready; an ended host's memory is let go$" "^swift: platform passed$"
                     "^devmgr: mmio-rng-acpi-_SB_.VR00: no firmware test/absent.bin$" "^mmio-rng: told to stop: its device is reset$"
                     "^W> devmgr: mmio-rng-acpi-_SB_.VR00 didn't stop its device in time: passed over$" "^devmgr: quiesced$"
                     "^athanor: launcher: platformtest ended with 0$"
                     "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
    add_test(NAME athanor-uefi-boot-passedover
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_PASSEDOVER_ESP} ${CROI_EDK2_DIR} 4
                     "^W> devmgr: mmio-rng-acpi-_SB_.VR00 didn't stop its device in time: passed over$"
                     "^W> devmgr: mmio-rng-acpi-_SB_.VR00: its device may still be writing: no other kernel can start in this one's place$" "^devmgr: quiesced$"
                     "2x:^athanor: launcher: warmboot: devmgr hasn't quieted the devices: they may still write memory; reboot instead$")
    set_tests_properties(athanor-uefi-boot-passedover PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=60;ATHANOR_MMIO_RNG=1")
    set_tests_properties(athanor-uefi-boot-platform PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=60;ATHANOR_MMIO_RNG=1")
  endif()
endif()
