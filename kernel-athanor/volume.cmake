# The volume variant, a board's: the plain image's services with /data on one partition of an NVMe disk that holds other systems. Its etc/drivers names
# the partition (records/nvme-volume), so its driver writes that and nothing else of any disk; its fs makes no volume. athanor_writes_no_nvme
# (variant.cmake) refuses the record to an image of any other name. Included by both arches' files after the plain variant.
set(_volume_index ${CMAKE_BINARY_DIR}/athanor-drivers-write-partition)
set(_volume_records ${_record_files})
list(FILTER _volume_records EXCLUDE REGEX "block/nvme/driver.manifest$")
list(APPEND _volume_records ${CMAKE_CURRENT_LIST_DIR}/records/nvme-volume)
add_custom_command(OUTPUT ${_volume_index}
  COMMAND ${CMAKE_COMMAND} -E cat ${_volume_records} > ${_volume_index}
  DEPENDS ${_volume_records}
  COMMENT "Making etc/drivers, with the partition that may be written")
set(ATHANOR_VOLUME_ENTRIES ${ATHANOR_PLAIN_ENTRIES})
list(FILTER ATHANOR_VOLUME_ENTRIES EXCLUDE REGEX "^etc/drivers=|^etc/manifests/(fs|crasher)\\.manifest=")
list(APPEND ATHANOR_VOLUME_ENTRIES etc/drivers=${_volume_index} etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume)
athanor_variant(volume ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_VOLUME_ENTRIES}" ${_volume_index} ${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-volume
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-volume.sh ${ATHANOR_VOLUME_ESP} ${CROI_EDK2_DIR} 4 ${ATHANOR_PLAIN_ESP})
  set_tests_properties(athanor-uefi-boot-volume PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_VX=${VX}")
endif()
