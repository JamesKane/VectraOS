# The device manager and what it runs (devmgr(8)): its program, the drivers in the system's form (cmake/CroiUser.cmake), the keyboard and mouse
# services their input goes to, and etc/drivers, every driver.manifest whose program is in the image. Included by both arches' files before the
# base bootfs, whose entries it adds to: ATHANOR_DEVICE_ENTRIES in any variant with hardware, ATHANOR_DEVICE_FILES for its DEPENDS.
# (The drivers still without a build here, and how Croi's made them: docs/unported.md.)
include(${PROJECT_SOURCE_DIR}/cmake/CroiUser.cmake)
croi_user_floor()
croi_user_sys()
set(_repo ${PROJECT_SOURCE_DIR})
set(_programs ${CMAKE_BINARY_DIR}/programs)
file(GLOB _virtio_blk CONFIGURE_DEPENDS ${_repo}/drivers/block/virtio-blk/lib/*.swift)
file(GLOB _nvme CONFIGURE_DEPENDS ${_repo}/drivers/block/nvme/lib/*.swift)
file(GLOB _virtio_input CONFIGURE_DEPENDS ${_repo}/drivers/input/virtio-input/lib/*.swift)
file(GLOB _virtio_console CONFIGURE_DEPENDS ${_repo}/drivers/serial/virtio-console/lib/*.swift)
file(GLOB _virtio_net CONFIGURE_DEPENDS ${_repo}/drivers/net/virtio-net/lib/*.swift)
file(GLOB _rge CONFIGURE_DEPENDS ${_repo}/drivers/net/rge/lib/*.swift)
set(_devmgr ${_repo}/drivers/devmgr/Main.swift ${_repo}/drivers/devmgr/Power.swift ${_repo}/drivers/devmgr/Stopping.swift ${_repo}/drivers/devmgr/FirmwareFiles.swift ${_repo}/drivers/devmgr/ACPIFiles.swift)
croi_user_program(${_programs}/devmgr PIE SYS IPC SWIFT ${_devmgr} ${_repo}/drivers/devmgr/Ending.swift)
croi_user_program(${_programs}/virtio-blk PIE SYS IPC SWIFT ${_repo}/drivers/block/virtio-blk/Main.swift ${_virtio_blk})
croi_user_program(${_programs}/nvme PIE SYS IPC SWIFT ${_repo}/drivers/block/nvme/Main.swift ${_repo}/drivers/block/nvme/Scratch.swift ${_nvme})
croi_user_program(${_programs}/virtio-input PIE SYS IPC SWIFT ${_repo}/drivers/input/virtio-input/Main.swift ${_virtio_input})
croi_user_program(${_programs}/virtio-console PIE SYS IPC SWIFT ${_repo}/drivers/serial/virtio-console/Main.swift ${_virtio_console})
croi_user_program(${_programs}/virtio-net PIE SYS IPC SWIFT ${_repo}/drivers/net/virtio-net/Main.swift ${_virtio_net})
croi_user_program(${_programs}/rge PIE SYS IPC SWIFT ${_repo}/drivers/net/rge/Main.swift ${_rge})
file(GLOB _virtio_snd CONFIGURE_DEPENDS ${_repo}/drivers/audio/virtio-snd/lib/*.swift)
file(GLOB _hda CONFIGURE_DEPENDS ${_repo}/drivers/audio/hda/lib/*.swift)
croi_user_program(${_programs}/virtio-snd PIE SYS IPC SWIFT ${_repo}/drivers/audio/virtio-snd/Main.swift ${_virtio_snd})
croi_user_program(${_programs}/hda PIE SYS IPC SWIFT ${_repo}/drivers/audio/hda/Main.swift ${_hda})
croi_user_program(${_programs}/virtio-gpu PIE SYS IPC SWIFT ${_repo}/drivers/display/virtio-gpu/Main.swift ${_repo}/drivers/display/virtio-gpu/Context3D.swift)
croi_user_program(${_programs}/linlon PIE SYS IPC SWIFT ${_repo}/drivers/display/linlon/Main.swift ${_repo}/drivers/display/linlon/Ends.swift ${_repo}/drivers/display/linlon/lib/Linlon.swift)
file(GLOB _dptx CONFIGURE_DEPENDS ${_repo}/drivers/display/dptx/lib/*.swift)
croi_user_program(${_programs}/dptx PIE SYS IPC SWIFT ${_repo}/drivers/display/dptx/Main.swift ${_dptx})
# SD host controllers; and the CIX Sky1's: its SCMI agent, and what resets and clocks its devices.
foreach(_d block/sdhci power/scmi clock/sky1-reset clock/sky1-audss)
  get_filename_component(_n ${_d} NAME)
  file(GLOB _lib CONFIGURE_DEPENDS ${_repo}/drivers/${_d}/lib/*.swift)
  croi_user_program(${_programs}/${_n} PIE SYS IPC SWIFT ${_repo}/drivers/${_d}/Main.swift ${_lib})
endforeach()
# USB host controllers, over the bus they share.
foreach(_d xhci ehci)
  file(GLOB _lib CONFIGURE_DEPENDS ${_repo}/drivers/usb/${_d}/lib/*.swift ${_repo}/drivers/usb/bus/*.swift ${_repo}/drivers/usb/lib/*.swift)
  croi_user_program(${_programs}/${_d} PIE SYS IPC SWIFT ${_repo}/drivers/usb/${_d}/Main.swift ${_lib})
endforeach()
croi_user_program(${_programs}/kbdfs PIE SYS IPC SWIFT ${_repo}/services/kbdfs/Main.swift)
croi_user_program(${_programs}/power PIE SYS IPC SWIFT ${_repo}/services/power/Main.swift ${_repo}/services/power/CoreClocks.swift ${_repo}/services/power/lib/Power.swift)
croi_user_program(${_programs}/time PIE SYS IPC SWIFT ${_repo}/services/time/Main.swift ${_repo}/services/time/lib/RTC.swift)
croi_user_program(${_programs}/mouse PIE SYS IPC SWIFT ${_repo}/services/mouse/Main.swift)

set(_records block/virtio-blk block/nvme block/sdhci input/virtio-input serial/virtio-console net/virtio-net net/rge audio/virtio-snd audio/hda display/virtio-gpu usb/xhci usb/ehci power/scmi clock/sky1-reset clock/sky1-audss)
set(_drivers_index ${CMAKE_BINARY_DIR}/athanor-drivers)
set(_record_files)
foreach(_r ${_records})
  list(APPEND _record_files ${_repo}/drivers/${_r}/driver.manifest)
endforeach()
add_custom_command(OUTPUT ${_drivers_index}
  COMMAND ${CMAKE_COMMAND} -E cat ${_record_files} > ${_drivers_index}
  COMMAND ${CMAKE_COMMAND} -DNAME=ordinary -DINDEX=${_drivers_index} -P ${CMAKE_CURRENT_LIST_DIR}/tools/check-writes.cmake
  DEPENDS ${_record_files}
  COMMENT "Making etc/drivers")

set(ATHANOR_DEVICE_ENTRIES etc/drivers=${_drivers_index} etc/manifests/devmgr.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/devmgr
    etc/manifests/kbdfs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/kbdfs etc/manifests/mouse.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/mouse
    etc/manifests/power.manifest=${_repo}/services/power/power.manifest)
set(ATHANOR_DEVICE_FILES ${_drivers_index})
foreach(_p devmgr virtio-blk nvme sdhci virtio-input virtio-console virtio-net rge virtio-snd hda virtio-gpu linlon dptx xhci ehci scmi sky1-reset sky1-audss kbdfs mouse power)
  list(APPEND ATHANOR_DEVICE_ENTRIES bin/${_p}=${_programs}/${_p})
  list(APPEND ATHANOR_DEVICE_FILES ${_programs}/${_p})
endforeach()
add_custom_target(athanor-devices DEPENDS ${ATHANOR_DEVICE_FILES})
