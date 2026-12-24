# An image's etc/drivers (INDEX, several separated by commas) names a partition of an NVMe disk to write (`write-partition`, driver(6)) only if the image's
# NAME is `volume` or `everydayvolume` (variant.cmake), and then it does. Run as each bootfs is made: a record names it, whatever the files that made the index are called.
string(REPLACE "," ";" INDEX "${INDEX}")
foreach(file ${INDEX})
  file(STRINGS ${file} named REGEX "^[ \t]*write-partition")
  if(named AND NOT NAME MATCHES "^(volume|everydayvolume)$")
    message(FATAL_ERROR "the ${NAME} image's ${file} says '${named}': only the volume and everydayvolume images may write a partition of an NVMe disk")
  endif()
  if(NOT named AND NAME MATCHES "^(volume|everydayvolume)$")
    message(FATAL_ERROR "the ${NAME} image's ${file} names no partition to write")
  endif()
endforeach()
