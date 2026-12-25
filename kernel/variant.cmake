# A boot variant of the tests: its own bootfs (the base entries with what the test changes or adds) on an ESP of its own, `esp-athanor-NAME`.
#   athanor_variant(NAME KERNEL-ELF "ENTRIES" [EXTRA-FILES...])    sets ATHANOR_NAME_ESP (upper case) in the caller's scope
#
# userboot runs the kernel's own probes before the launcher in an image that has them (athanor/hello): the base image, which athanor-uefi-boot and the
# tests of the kernel boot, and the reboot and tone images, which are a board's. The others start at the launcher, their probes left out here.
set(ATHANOR_PROBED_VARIANTS reboot tone)
set(ATHANOR_PROBES hello floor status nodecat echod echocall echocount nodesrv nodeget hwprobe conformance smpstress fbprobe screenlog pageuser gfxprobe dispatchtest
    inputprobe)
#
#
# No image writes an NVMe disk but three, each by its name. The `scratch` variant has the build of the nvme driver that may write QEMU's scratch disk
# (programs/nvme-scratch). The `volume` variant (volume.cmake), a board's, has a record that names one partition which may be written
# (`write-partition`, driver(6)), and so has `everydayvolume` (everyday.cmake), the board's desktop on it. Every other, the board's test image among them, is refused either, here as the tree is configured, by the
# files' names, and as its bootfs is made, by what its etc/drivers says (check-writes.cmake).
function(athanor_writes_no_nvme name entries)
  if("${entries}" MATCHES "nvme-scratch" AND NOT name STREQUAL "scratch")
    message(FATAL_ERROR "the ${name} image holds the nvme driver that writes: only the scratch variant may (drivers/block/nvme/Scratch.swift)")
  endif()
  if("${entries}" MATCHES "write-partition|records/nvme-volume" AND NOT name MATCHES "^(volume|everydayvolume)$")
    message(FATAL_ERROR "the ${name} image's drivers may write a partition of an NVMe disk: only the volume and everydayvolume variants' may (volume.cmake, everyday.cmake)")
  endif()
endfunction()

# The command that checks, as image NAME is made of ENTRIES, that its etc/drivers names no partition to write unless NAME is `volume` or `everydayvolume`.
function(athanor_writes_check out name entries)
  set(index "")
  foreach(e ${entries})
    if(e MATCHES "^etc/drivers=(.*)$")
      list(APPEND index ${CMAKE_MATCH_1})
    endif()
  endforeach()
  list(JOIN index "," index)
  set(${out} COMMAND ${CMAKE_COMMAND} -DNAME=${name} -DINDEX=${index} -P ${PROJECT_SOURCE_DIR}/kernel/tools/check-writes.cmake PARENT_SCOPE)
endfunction()

# ALL: a plain build makes the image; empty (run.cmake), it is made when asked for.
set(ATHANOR_VARIANT_ALL ALL)
# The log on a board's screen (console(4)), for the images that have no desktop: it keeps the screen until the machine restarts.
set(ATHANOR_SCREEN_LOG etc/manifests/console.manifest=${PROJECT_SOURCE_DIR}/services/console/console.manifest)

function(athanor_variant name kernel entries)
  athanor_writes_no_nvme(${name} "${entries};${ARGN}")
  athanor_writes_check(check ${name} "${entries}")
  if(NOT name IN_LIST ATHANOR_PROBED_VARIANTS)
    list(JOIN ATHANOR_PROBES "|" probes)
    list(FILTER entries EXCLUDE REGEX "^athanor/(${probes})=")
  endif()
  athanor_image_files(files ${entries})
  string(TOUPPER ${name} upper)
  set(bootfs ${CMAKE_BINARY_DIR}/athanor-${name}-bootfs.img)
  add_custom_command(OUTPUT ${bootfs}
    ${check}
    COMMAND ${VX} mkbootfs ${bootfs} ${entries}
    DEPENDS vx ${VX} ${kernel} ${ATHANOR_USER_ELFS} ${_athanor_manifests} ${files} ${ARGN}
    COMMENT "Making the Athanor ${name}-test bootfs")
  set(esp ${CMAKE_BINARY_DIR}/esp-athanor-${name})
  # ATHANOR_<NAME>_CMDLINE: a command line of its own, else every image's.
  set(cmdline ${CMAKE_BINARY_DIR}/athanor-cmdline)
  if(ATHANOR_${upper}_CMDLINE)
    set(cmdline ${ATHANOR_${upper}_CMDLINE})
  endif()
  add_custom_target(athanor-${name}-esp ${ATHANOR_VARIANT_ALL}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${esp}/EFI/BOOT ${esp}/croi
    COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${esp}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${kernel} ${esp}/croi/kernel.elf
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${bootfs} ${esp}/croi/bootfs.img
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${cmdline} ${esp}/croi/cmdline
    DEPENDS loader-efi ${kernel} ${bootfs})
  set(ATHANOR_${upper}_ESP ${esp} PARENT_SCOPE)
endfunction()
