# The GPU stack's boot: Loinnir's draw tests (loinnir(2)) through our Vulkan loader, the Venus client driver and virtio-gpu(3)'s 3D side, on the
# GPU of the machine QEMU runs on. The image is devmgr, what it runs and the test. QEMU needs a GL virtio GPU for it, which no Mac's has, so
# there is no ctest: tools/check-venus.sh runs it where there is one. Included by both arches' files after programs.cmake.
set(_repo ${PROJECT_SOURCE_DIR})
set(_manifests ${CMAKE_CURRENT_LIST_DIR}/manifests-test)
file(GLOB _loinnir_test CONFIGURE_DEPENDS ${_repo}/graphics/loinnir/tests/native/*.swift)
# (VulkanDriversNative: the loader calls its driver registry, which nothing imports.)
croi_user_program(${_programs}/loinnir-test PIE SYS IPC UNMARKED MODULES VulkanDriversNative SWIFT ${_loinnir_test}
  ${_repo}/graphics/loinnir/tests/native/generated/LoinnirShaders.swift
  ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift
  INCLUDES ${_repo}/graphics/vulkan/c/include ${_repo}/graphics/venus/c/include)
set(ATHANOR_VENUS_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_VENUS_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_VENUS_ENTRIES ${_device_manifests} bin/loinnir-test=${_programs}/loinnir-test
     etc/manifests/loinnir-test.manifest=${_manifests}/loinnir-test)
athanor_variant(venus ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_VENUS_ENTRIES}" ${_programs}/loinnir-test ${_manifests}/loinnir-test)

# Radharc's GPU renderer (radharc(4)) in an image of its own: Radharc composing on the GPU with a window of Loinnir's on it, then scenes in each
# shipped theme composed offscreen and compared with the CPU renderer's; UIGPU's display lists too. `check-venus.sh ... compose-test` runs it.
croi_user_program(${_programs}/compose-test PIE SYS IPC UNMARKED MODULES VulkanDriversNative SWIFT ${_repo}/services/radharc/tests/gpu/Main.swift
  ${_repo}/services/radharc/tests/gpu/LoinnirPresent.swift ${_repo}/services/radharc/tests/gpu/ImportedWindow.swift ${_repo}/services/radharc/tests/gpu/Mappings.swift
  ${_repo}/ui/gpu/tests/native/UIGPUCheck.swift ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift
  INCLUDES ${_repo}/graphics/vulkan/c/include ${_repo}/graphics/venus/c/include)
set(ATHANOR_COMPOSE_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_COMPOSE_ENTRIES EXCLUDE REGEX "^etc/manifests/(desktop-test|base-test|log-test|plumb-test|crasher|flaky|levels|levels-warn|wedge)\\.manifest=")
list(APPEND ATHANOR_COMPOSE_ENTRIES bin/compose-test=${_programs}/compose-test etc/manifests/compose-test.manifest=${_manifests}/compose-test)
athanor_variant(compose ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_COMPOSE_ENTRIES}" ${_programs}/compose-test ${_manifests}/compose-test)
# Without a GPU that renders, on QEMU's 2D virtio GPU: the image starts, Radharc says what composes, and the test says there is nothing for it.
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-compose
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_COMPOSE_ESP} ${CROI_EDK2_DIR} 4
                   "^radharc: composing on the CPU: no GPU that renders \\(.+\\)$" "^compose-test: radharc with the second eight: mappings [0-9]+ windows [0-9]+ images 1[6-9]$"
                   "^compose-test: a CPU's image goes to Radharc to be read only$" "^compose-test: no GPU that renders: nothing more judged$")
  set_tests_properties(athanor-uefi-boot-compose PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
endif()

# Deskbar's menu in an image of its own, opened and closed again and again, its rows looked for in what Radharc composed (user/test/swift/MenuTest.swift):
# `check-venus.sh ... menutest` runs it on a GPU that renders, the ctest on the CPU's renderer.
croi_user_program(${_programs}/menutest PIE SYS IPC SWIFT ${_repo}/user/test/swift/MenuTest.swift ${_repo}/user/test/swift/BoardGPU.swift ${_repo}/drivers/gpu/mali/lib/Farewell.swift ${_repo}/shell/deskbar/tests/native/Menu.swift)
set(_menu_entries ${ATHANOR_COMPOSE_ENTRIES})
list(FILTER _menu_entries EXCLUDE REGEX "^etc/manifests/compose-test[.]manifest=")
list(APPEND _menu_entries bin/menutest=${_programs}/menutest etc/manifests/menutest.manifest=${_manifests}/menutest-alone
     etc/manifests/deskbar.manifest=${_manifests}/deskbar-board etc/manifests/notices.manifest=${_repo}/shell/notices/notices.manifest)
athanor_variant(menu ${ATHANOR_KERNEL_IMAGE} "${_menu_entries}" ${_programs}/menutest ${_manifests}/menutest-alone ${_manifests}/deskbar-board
                ${_repo}/shell/notices/notices.manifest)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-menu
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_MENU_ESP} ${CROI_EDK2_DIR} 4 "^menutest: on renderer cpu "
                   "^menutest: passed \\([1-9][0-9]* checks\\)$" "^athanor: launcher: menutest ended with 0$")
  set_tests_properties(athanor-uefi-boot-menu PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
endif()

# The gpuprobe variant, for the Sky1's board: the reboot image with the Mali GPU's driver (mali(3)) and no firmware for it, so devmgr powers the GPU
# up, the driver reads what it is and stops there, and the machine reboots (user/test/swift/GPUProbe.swift). No other image has the driver.
if(CROI_ARCH STREQUAL "arm64")
  file(GLOB _mali CONFIGURE_DEPENDS ${_repo}/drivers/gpu/mali/*.swift ${_repo}/drivers/gpu/mali/lib/*.swift)
  list(FILTER _mali EXCLUDE REGEX "/ModelFirmware[.]swift$")
  croi_user_program(${_programs}/mali PIE SYS IPC SWIFT ${_mali} ${_repo}/lib/pagetables/PageTables/PageTableFormat.swift
    ${_repo}/lib/pagetables/PageTables/PageTableBuilder.swift ${_repo}/lib/pagetables/PageTables/GPUPageTable.swift)
  croi_user_program(${_programs}/gpuprobe PIE SYS IPC SWIFT ${_repo}/user/test/swift/GPUProbe.swift)
  set(_mali_index ${CMAKE_BINARY_DIR}/athanor-drivers-mali)
  add_custom_command(OUTPUT ${_mali_index}
    COMMAND ${CMAKE_COMMAND} -E cat ${_drivers_index} ${_repo}/drivers/gpu/mali/driver.manifest > ${_mali_index}
    DEPENDS ${_drivers_index} ${_repo}/drivers/gpu/mali/driver.manifest)
  set(_gpuprobe_entries ${ATHANOR_REBOOT_ENTRIES})
  list(FILTER _gpuprobe_entries EXCLUDE REGEX "^etc/(drivers|manifests/base-test[.]manifest)=")
  list(APPEND _gpuprobe_entries etc/drivers=${_mali_index} bin/mali=${_programs}/mali bin/gpuprobe=${_programs}/gpuprobe
       etc/manifests/base-test.manifest=${_manifests}/gpuprobe)
  athanor_variant(gpuprobe ${ATHANOR_KERNEL_IMAGE} "${_gpuprobe_entries}" ${_mali_index} ${_programs}/mali ${_programs}/gpuprobe ${_programs}/net
                  ${_programs}/nettest ${_manifests}/gpuprobe)
  # The gpufirmware variant: the same with the GPU's firmware, which the driver boots; three jobs, the firmware halted, and only then a reboot
  # (user/test/swift/GPUFirmware.swift). The firmware is the package's (firmware/packages/mali-csf.pkg) from .cache/firmware (`vx firmware fetch`):
  # without it the image is made all the same, and its driver says there is none.
  set(_board_gpu ${_repo}/user/test/swift/BoardGPU.swift ${_repo}/drivers/gpu/mali/lib/Farewell.swift)
  croi_user_program(${_programs}/gpufirmware PIE SYS IPC SWIFT ${_repo}/user/test/swift/GPUFirmware.swift ${_board_gpu})
  set(_gpufirmware_entries ${ATHANOR_REBOOT_ENTRIES})
  list(FILTER _gpufirmware_entries EXCLUDE REGEX "^etc/(drivers|manifests/base-test[.]manifest)=")
  list(APPEND _gpufirmware_entries etc/drivers=${_mali_index} bin/mali=${_programs}/mali bin/gpufirmware=${_programs}/gpufirmware
       etc/manifests/base-test.manifest=${_manifests}/gpufirmware)
  file(STRINGS ${_repo}/firmware/packages/mali-csf.pkg _line REGEX "^file ")
  string(REPLACE " " ";" _words "${_line}")
  list(GET _words 1 _path)
  list(GET _words 2 _sha)
  set(_blob ${_repo}/.cache/firmware/${_path})
  file(GLOB _cached CONFIGURE_DEPENDS ${_blob})  # fetched later, it is found by the next build
  if(_cached)
    file(SHA256 ${_blob} _actual)
    if(NOT _actual STREQUAL _sha)
      message(FATAL_ERROR "firmware ${_blob}: SHA-256 ${_actual}, its package says ${_sha}")
    endif()
    set(_blob_entry lib/firmware/${_path}=${_blob})
    list(APPEND _gpufirmware_entries ${_blob_entry})
  else()
    set(ATHANOR_NO_FIRMWARE "the board's GPU images have no firmware for the Mali, so its GPU is not used: get it with `vx firmware fetch`, then build again (${_blob} isn't there)")
    message(NOTICE "** ${ATHANOR_NO_FIRMWARE}")
    set(_blob)
    set(_blob_entry)
  endif()
  athanor_variant(gpufirmware ${ATHANOR_KERNEL_IMAGE} "${_gpufirmware_entries}" ${_mali_index} ${_programs}/mali ${_programs}/gpufirmware
                  ${_programs}/net ${_programs}/nettest ${_manifests}/gpufirmware ${_blob})
  # The gpuloinnir variant: devmgr and its drivers, the Mali's firmware and loinnir-test, which gpuapp has the launcher start; the firmware is
  # halted once it has ended, and only then the machine reboots (user/test/swift/GPUApp.swift). It has no fs, so nothing is written.
  croi_user_program(${_programs}/gpuapp PIE SYS IPC SWIFT ${_repo}/user/test/swift/GPUApp.swift ${_board_gpu})
  set(_gpuloinnir_entries ${ATHANOR_DRIVER_ENTRIES})
  list(FILTER _gpuloinnir_entries EXCLUDE REGEX "^etc/drivers=|devicetest")
  list(APPEND _gpuloinnir_entries etc/drivers=${_mali_index} bin/mali=${_programs}/mali bin/gpuapp=${_programs}/gpuapp bin/loinnir-test=${_programs}/loinnir-test
       etc/manifests/console.manifest=${_repo}/services/console/console.manifest
       etc/manifests/base-test.manifest=${_manifests}/gpuapp-loinnir etc/manifests/loinnir-test.manifest=${_manifests}/loinnir-test-board ${_blob_entry})
  athanor_variant(gpuloinnir ${ATHANOR_KERNEL_IMAGE} "${_gpuloinnir_entries}" ${_mali_index} ${_programs}/mali ${_programs}/gpuapp ${_programs}/loinnir-test
                  ${_manifests}/gpuapp-loinnir ${_manifests}/loinnir-test-board ${_blob})
  # The gpucompose variant: the compose image's desktop with the Mali and its firmware, Radharc composing on it, and Deskbar, a terminal and the
  # notices. After compose-test, gpuwindow (user/test/swift/GPUWindow.swift) keeps a window of Loinnir's on it for three minutes, to be used.
  croi_user_program(${_programs}/gpuwindow PIE SYS IPC UNMARKED MODULES VulkanDriversNative SWIFT ${_repo}/user/test/swift/GPUWindow.swift
    ${_repo}/graphics/loinnir/tests/native/generated/LoinnirShaders.swift
    INCLUDES ${_repo}/graphics/vulkan/c/include ${_repo}/graphics/venus/c/include)
  set(_gpucompose_entries ${ATHANOR_COMPOSE_ENTRIES})
  list(FILTER _gpucompose_entries EXCLUDE REGEX "^etc/(drivers|manifests/compose-test[.]manifest)=")
  file(GLOB _icons CONFIGURE_DEPENDS ${_repo}/ui/icons/files/*.icon)
  foreach(_icon ${_icons})
    get_filename_component(_name ${_icon} NAME)
    list(APPEND _gpucompose_entries lib/icons/${_name}=${_icon})
  endforeach()
  list(APPEND _gpucompose_entries bin/mali=${_programs}/mali bin/gpuapp=${_programs}/gpuapp
       etc/manifests/base-test.manifest=${_manifests}/gpuapp-compose etc/manifests/compose-test.manifest=${_manifests}/compose-test-board ${_blob_entry}
       bin/menutest=${_programs}/menutest etc/manifests/menutest.manifest=${_manifests}/menutest
       bin/gpuwindow=${_programs}/gpuwindow etc/manifests/gpuwindow.manifest=${_manifests}/gpuwindow
       etc/manifests/deskbar.manifest=${_manifests}/deskbar-board etc/manifests/terminal.manifest=${_manifests}/terminal-board
       etc/manifests/notices.manifest=${_repo}/shell/notices/notices.manifest)
  # The gpudisplay variant: the same with linlon(3), so Radharc draws into the display engine's images and it flips them. No other image has its
  # record: the display stays on firmware's buffer in every other.
  set(_linlon_index ${CMAKE_BINARY_DIR}/athanor-drivers-linlon)
  add_custom_command(OUTPUT ${_linlon_index}
    COMMAND ${CMAKE_COMMAND} -E cat ${_mali_index} ${_repo}/drivers/display/linlon/driver.manifest > ${_linlon_index}
    DEPENDS ${_mali_index} ${_repo}/drivers/display/linlon/driver.manifest)
  foreach(_v gpucompose gpudisplay)
    set(_index ${_mali_index})
    if(_v STREQUAL "gpudisplay")
      set(_index ${_linlon_index})
    endif()
    athanor_variant(${_v} ${ATHANOR_KERNEL_IMAGE} "${_gpucompose_entries};etc/drivers=${_index}" ${_index} ${_programs}/mali ${_programs}/gpuapp ${_programs}/compose-test
                  ${_programs}/gpuwindow ${_programs}/menutest ${_manifests}/menutest ${_manifests}/gpuapp-compose ${_manifests}/compose-test-board ${_manifests}/gpuwindow
                  ${_manifests}/deskbar-board ${_manifests}/terminal-board ${_repo}/shell/notices/notices.manifest ${_blob})
  endforeach()
  # The gpumenu variant: gpucompose's desktop without compose-test, for Deskbar's menu alone.
  set(_gpumenu_entries ${_gpucompose_entries})
  list(FILTER _gpumenu_entries EXCLUDE REGEX "^etc/manifests/base-test[.]manifest=")
  athanor_variant(gpumenu ${ATHANOR_KERNEL_IMAGE} "${_gpumenu_entries};etc/manifests/base-test.manifest=${_manifests}/gpuapp-menu;etc/drivers=${_mali_index}"
                  ${_mali_index} ${_programs}/mali ${_programs}/gpuapp ${_programs}/gpuwindow ${_programs}/menutest ${_manifests}/menutest ${_manifests}/gpuapp-menu
                  ${_manifests}/gpuwindow ${_manifests}/deskbar-board ${_manifests}/terminal-board ${_repo}/shell/notices/notices.manifest ${_blob})
  # The gpumode variant: gpudisplay's desktop with dptx(3) too, so linlon(3) has the monitor's modes and Radharc sets the preferred one as it
  # starts; where firmware's timing is that mode's, it is kept, and the picture doesn't stop. A minute of
  # gpuwindow's window and a reboot, which gives firmware's mode back whatever the screen shows.
  set(_dptx_index ${CMAKE_BINARY_DIR}/athanor-drivers-dptx)
  add_custom_command(OUTPUT ${_dptx_index}
    COMMAND ${CMAKE_COMMAND} -E cat ${_linlon_index} ${_repo}/drivers/display/dptx/driver.manifest > ${_dptx_index}
    DEPENDS ${_linlon_index} ${_repo}/drivers/display/dptx/driver.manifest)
  set(_gpumode_entries ${_gpucompose_entries})
  list(FILTER _gpumode_entries EXCLUDE REGEX "^etc/manifests/(base-test|gpuwindow|menutest|compose-test)[.]manifest=")
  athanor_variant(gpumode ${ATHANOR_KERNEL_IMAGE} "${_gpumode_entries};etc/manifests/base-test.manifest=${_manifests}/gpuapp-mode;etc/manifests/gpuwindow.manifest=${_manifests}/gpuwindow-minute;etc/drivers=${_dptx_index}"
                  ${_dptx_index} ${_programs}/mali ${_programs}/gpuapp ${_programs}/gpuwindow ${_programs}/dptx ${_programs}/linlon ${_manifests}/gpuapp-mode
                  ${_manifests}/gpuwindow-minute ${_manifests}/deskbar-board ${_manifests}/terminal-board ${_repo}/shell/notices/notices.manifest ${_blob})
  # The gpumodeback variant: the same with a linlon of its own, which takes the path down for the first mode whatever runs and ends itself
  # halfway (user/test/swift/LinlonEnds.swift); the next has the output to bring back. bin/linlon in every other image has no such step.
  if(CROI_DEBUG)
    croi_user_program(${_programs}/linlon-ends PIE SYS IPC SWIFT ${_repo}/drivers/display/linlon/Main.swift ${_repo}/user/test/swift/LinlonEnds.swift
      ${_repo}/drivers/display/linlon/lib/Linlon.swift)
    set(_gpumodeback_entries ${_gpumode_entries})
    list(FILTER _gpumodeback_entries EXCLUDE REGEX "^bin/linlon=")
    athanor_variant(gpumodeback ${ATHANOR_KERNEL_IMAGE} "${_gpumodeback_entries};bin/linlon=${_programs}/linlon-ends;etc/manifests/base-test.manifest=${_manifests}/gpuapp-mode;etc/manifests/gpuwindow.manifest=${_manifests}/gpuwindow-minute;etc/drivers=${_dptx_index}"
                    ${_dptx_index} ${_programs}/mali ${_programs}/gpuapp ${_programs}/gpuwindow ${_programs}/dptx ${_programs}/linlon-ends ${_manifests}/gpuapp-mode
                    ${_manifests}/gpuwindow-minute ${_manifests}/deskbar-board ${_manifests}/terminal-board ${_repo}/shell/notices/notices.manifest ${_blob})
  endif()
  if(ATHANOR_QEMU)
    if(CROI_DEBUG)
      add_test(NAME athanor-uefi-boot-gpumodeback
               COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPUMODEBACK_ESP} ${CROI_EDK2_DIR} 4 "^gpuapp: desktop: deskbar, terminal and notices run$" "^gpuapp: gpuwindow: exited 1 ")
      set_tests_properties(athanor-uefi-boot-gpumodeback PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
    endif()
    add_test(NAME athanor-uefi-boot-gpumode
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPUMODE_ESP} ${CROI_EDK2_DIR} 4 "^gpuapp: desktop: deskbar, terminal and notices run$" "^gpuapp: gpuwindow: exited 1 ")
    set_tests_properties(athanor-uefi-boot-gpumode PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
    add_test(NAME athanor-uefi-boot-gpufirmware
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPUFIRMWARE_ESP} ${CROI_EDK2_DIR} 4 "^gpufirmware: no Mali GPU$")
    set_tests_properties(athanor-uefi-boot-gpufirmware PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=120")
    add_test(NAME athanor-uefi-boot-gpuloinnir
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPULOINNIR_ESP} ${CROI_EDK2_DIR} 4 "^gpuapp: no Mali GPU$" "^gpuapp: loinnir-test is started$"
                     "^gpuapp: loinnir-test: exited 1 ")
    set_tests_properties(athanor-uefi-boot-gpuloinnir PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=120")
    add_test(NAME athanor-uefi-boot-gpucompose
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPUCOMPOSE_ESP} ${CROI_EDK2_DIR} 4 "^gpuapp: no Mali GPU$" "^gpuapp: compose-test is started$" "^radharc: composing on the CPU: no GPU that renders \\(.+\\)$"
                     "^compose-test: no GPU that renders: nothing more judged$" "^gpuapp: compose-test: exited 1 "
                     "^gpuapp: desktop: deskbar, terminal and notices run$" "^menutest: passed \\([1-9][0-9]* checks\\)$" "^gpuapp: gpuwindow: exited 1 ")
    set_tests_properties(athanor-uefi-boot-gpucompose PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
    add_test(NAME athanor-uefi-boot-gpumenu
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPUMENU_ESP} ${CROI_EDK2_DIR} 4 "^gpuapp: desktop: deskbar, terminal and notices run$" "^menutest: passed \\([1-9][0-9]* checks\\)$" "^gpuapp: gpuwindow: exited 1 ")
    set_tests_properties(athanor-uefi-boot-gpumenu PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
    add_test(NAME athanor-uefi-boot-gpuprobe
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GPUPROBE_ESP} ${CROI_EDK2_DIR} 4 "^gpuprobe: no Mali GPU$")
    set_tests_properties(athanor-uefi-boot-gpuprobe PROPERTIES ENVIRONMENT "ATHANOR_ARCH=arm64;ATHANOR_BOOT_SECONDS=120")
  endif()
endif()
