# The volume variant, a board's: fs on one partition of an NVMe disk that holds other systems, and as little else as shows that it works: no desktop, no
# apps of the volume (no etc/launcher/apps) and none of the launcher's records (etc/launcher/no-records), each of which would write there too. Its etc/drivers names
# the partition (records/nvme-volume), so its driver writes that and nothing else of any disk; its fs makes no volume. athanor_writes_no_nvme
# (variant.cmake) refuses the record to an image of any other name. The volumedry variant is the same image but for one word of the record
# (records/nvme-volume-dry): its driver says which partition and blocks it would write, and writes nothing. Included by both arches' files after the plain variant.
set(_volume_records ${_record_files})
list(FILTER _volume_records EXCLUDE REGEX "(block/nvme|block/sdhci|net/[a-z-]+|audio/[a-z-]+|display/[a-z-]+)/driver.manifest$")
# A debug kernel whose userboot doesn't start runs its test harness, which on the board resets the Samsung's controller and reads that disk itself
# (kernel/src/S6.swift): not in an image for that disk.
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-volume-cmdline CONTENT "${ATHANOR_CMDLINE} athanor.selftest=0\n")
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-volumedry-cmdline CONTENT "${ATHANOR_CMDLINE} athanor.selftest=0 volume-run.step=dry\n")
# What runs there with nobody to ask, and ends by itself (volume-run(8)): `volume-run.step=` on the command line names the step. The dry image names
# its own; the volume image names none, and does nothing, until its croi/cmdline is given one (tools/volume-step.sh).
croi_user_program(${_programs}/volume-run PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/user/test/swift/VolumeRun.swift)
# The cpu link's end is not the launch's (`until`): a board has no serial device for it, so it ends at once, and the run would be stopped with it.
file(READ ${CMAKE_CURRENT_LIST_DIR}/manifests/cpu _cpu)
string(REPLACE "\nuntil\n" "\n" _cpu "${_cpu}")
# And the console, whose window is the desktop's, isn't here.
string(REPLACE "\nmount /dev/kprint console/kprint\n" "\n" _cpu "${_cpu}")
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-volume-no-records CONTENT "The launcher writes no records on this image's volume (launcher(8)).\n")
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-volume-cpu.manifest CONTENT "${_cpu}" @ONLY)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${CMAKE_CURRENT_LIST_DIR}/manifests/cpu)
foreach(_v volume volumedry)
  string(TOUPPER ${_v} _upper)
  set(_record ${CMAKE_CURRENT_LIST_DIR}/records/nvme-volume)
  set(_index ${CMAKE_BINARY_DIR}/athanor-drivers-write-partition)
  if(_v STREQUAL "volumedry")
    set(_record ${_record}-dry)
    set(_index ${CMAKE_BINARY_DIR}/athanor-drivers-show-partition)
  endif()
  add_custom_command(OUTPUT ${_index}
    COMMAND ${CMAKE_COMMAND} -E cat ${_volume_records} ${_record} > ${_index}
    DEPENDS ${_volume_records} ${_record}
    COMMENT "Making etc/drivers, with the partition that ${_v} names")
  set(_entries ${ATHANOR_PLAIN_ENTRIES})
  list(FILTER _entries INCLUDE REGEX "^athanor/(kernel[.]elf|userboot|launcher)=|^etc/manifests/(bootfs|devmgr|kbdfs|mouse)[.]manifest=|^bin/(bootfs|console|devmgr|kbdfs|mouse|fs|cpu|rc|disk|ls|cat|mkdir|rm|mv|cp|touch|sleep|dd|cksum|date|ps|kill|log|poweroff|reboot|restart|start|nvme|virtio-blk|virtio-input|virtio-console|xhci|ehci|scmi|sky1-reset|sky1-audss)=")
  list(APPEND _entries ${ATHANOR_SCREEN_LOG} etc/drivers=${_index} etc/launcher/no-records=${CMAKE_BINARY_DIR}/athanor-volume-no-records etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume
       etc/manifests/cpu.manifest=${CMAKE_BINARY_DIR}/athanor-volume-cpu.manifest
       bin/volume-run=${_programs}/volume-run etc/manifests/volume-run.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/volume-run)
  set(ATHANOR_${_upper}_CMDLINE ${CMAKE_BINARY_DIR}/athanor-${_v}-cmdline)
  athanor_variant(${_v} ${ATHANOR_KERNEL_IMAGE} "${_entries}" ${_index} ${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume
                  ${_programs}/volume-run ${CMAKE_CURRENT_LIST_DIR}/manifests-test/volume-run)
endforeach()
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-volume
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-volume.sh ${ATHANOR_VOLUME_ESP} ${CROI_EDK2_DIR} 4 ${ATHANOR_PLAIN_ESP} ${ATHANOR_VOLUMEDRY_ESP})
  # The run, and its power cuts in three parts, each on disks of its own, so that they can run side by side.
  set(_runs)
  foreach(_part run cut-writing cut-removing cut-between)
    add_test(NAME athanor-uefi-boot-volume-${_part} COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-volume-run.sh ${_part} ${ATHANOR_VOLUME_ESP} ${CROI_EDK2_DIR} 4)
    list(APPEND _runs athanor-uefi-boot-volume-${_part})
  endforeach()
  set_tests_properties(athanor-uefi-boot-volume ${_runs} PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_VX=${VX}")
endif()
