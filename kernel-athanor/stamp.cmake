# Every program carries the stamp of the kernel's interface (linkmap(6)): an app of the volume without it is refused, so each that can be installed must
# have it, tier 1's too where they are built. Included last, by both arches' files.
get_property(_stamped GLOBAL PROPERTY CROI_USER_PROGRAMS)
foreach(_e ${_tier1_entries})
  if("${_e}" MATCHES "^bin/[^=]*=(.*)$")
    list(APPEND _stamped ${CMAKE_MATCH_1})
  endif()
endforeach()
list(REMOVE_DUPLICATES _stamped)
add_test(NAME athanor-abi-stamp COMMAND ${VX} abi-stamp ${PROJECT_SOURCE_DIR}/kernel-athanor/tests/abi-golden.txt ${_stamped})
