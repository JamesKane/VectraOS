# The slots variant: an installed system (its ESP is the disk's, which the test makes with install-stick.sh) with fatfs on that ESP (`esp`), update, and the
# launcher's commit. The test sends this image over the cpu link and the loader reads it at each of five boots, so it holds what those boots run and
# nothing else. Included by both arches' files after plain.cmake, whose kernel it has.
set(ATHANOR_SLOTS_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_SLOTS_ENTRIES INCLUDE REGEX "^athanor/(kernel[.]elf|userboot|launcher)=|^bin/(bootfs|devmgr|kbdfs|mouse|virtio-blk|virtio-console|fatfs|cpu|rc|sleep|update)=|^etc/manifests/(bootfs|devmgr|kbdfs|mouse)[.]manifest=|^etc/rc/say=")
set(_slots_records ${PROJECT_SOURCE_DIR}/drivers/block/virtio-blk/driver.manifest ${PROJECT_SOURCE_DIR}/drivers/serial/virtio-console/driver.manifest)
add_custom_command(OUTPUT ${CMAKE_BINARY_DIR}/athanor-drivers-slots
  COMMAND ${CMAKE_COMMAND} -E cat ${_slots_records} > ${CMAKE_BINARY_DIR}/athanor-drivers-slots
  DEPENDS ${_slots_records}
  COMMENT "Making etc/drivers of the slots variant")
set(_slots_files ${CMAKE_CURRENT_LIST_DIR}/manifests-test/slots-base ${CMAKE_CURRENT_LIST_DIR}/manifests-test/cpu-slots
    ${CMAKE_CURRENT_LIST_DIR}/manifests-test/autocommit ${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest ${CMAKE_BINARY_DIR}/athanor-drivers-slots)
list(APPEND ATHANOR_SLOTS_ENTRIES etc/drivers=${CMAKE_BINARY_DIR}/athanor-drivers-slots
     etc/manifests/base-test.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/slots-base etc/manifests/cpu.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/cpu-slots
     etc/manifests/esp.manifest=${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest etc/manifests/autocommit.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests-test/autocommit)
athanor_variant(slots ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_SLOTS_ENTRIES}" ${_slots_files} ${CMAKE_BINARY_DIR}/athanor-cmdline)
