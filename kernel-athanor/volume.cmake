# The volume variant, a board's: the plain image's services with /data on one partition of an NVMe disk that holds other systems. Its etc/drivers names
# the partition (records/nvme-volume), so its driver writes that and nothing else of any disk; its fs makes no volume. athanor_writes_no_nvme
# (variant.cmake) refuses the record to an image of any other name. The volumedry variant is the same image but for one word of the record
# (records/nvme-volume-dry): its driver says which partition and blocks it would write, and writes nothing. Included by both arches' files after the plain variant.
set(_volume_records ${_record_files})
list(FILTER _volume_records EXCLUDE REGEX "block/nvme/driver.manifest$")
# A debug kernel whose userboot doesn't start runs its test harness, which on the board resets the Samsung's controller and reads that disk itself
# (kernel/src/S6.swift): not in an image for that disk.
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/athanor-volume-cmdline CONTENT "${ATHANOR_CMDLINE} athanor.selftest=0\n")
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
  list(FILTER _entries EXCLUDE REGEX "^etc/drivers=|^etc/manifests/(fs|crasher)\\.manifest=")
  list(APPEND _entries etc/drivers=${_index} etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume)
  set(ATHANOR_${_upper}_CMDLINE ${CMAKE_BINARY_DIR}/athanor-volume-cmdline)
  athanor_variant(${_v} ${ATHANOR_KERNEL_IMAGE} "${_entries}" ${_index} ${CMAKE_CURRENT_LIST_DIR}/manifests/fs-volume)
endforeach()
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-volume
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-volume.sh ${ATHANOR_VOLUME_ESP} ${CROI_EDK2_DIR} 4 ${ATHANOR_PLAIN_ESP} ${ATHANOR_VOLUMEDRY_ESP})
  set_tests_properties(athanor-uefi-boot-volume PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_VX=${VX}")
endif()
