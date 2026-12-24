# The file system's programs in the system's form (cmake/CroiUser.cmake), in every image with hardware. Included by both arches' files after
# devices.cmake, whose lists it adds to.
set(_repo ${PROJECT_SOURCE_DIR})
set(_programs ${CMAKE_BINARY_DIR}/programs)
croi_user_program(${_programs}/fs PIE SYS IPC SWIFT ${_repo}/services/fs/Main.swift)
croi_user_program(${_programs}/fatfs PIE SYS IPC SWIFT ${_repo}/services/fatfs/Main.swift)
croi_user_program(${_programs}/bootfs PIE SYS IPC SWIFT ${_repo}/services/bootfs/Main.swift)
set(_files fs fatfs bootfs)
set(_elfs ${_files})
list(TRANSFORM _elfs PREPEND ${_programs}/)
add_custom_target(athanor-files DEPENDS ${_elfs})
foreach(_p ${_files})
  list(APPEND ATHANOR_DEVICE_ENTRIES bin/${_p}=${_programs}/${_p})
endforeach()
list(APPEND ATHANOR_DEVICE_FILES ${_elfs})
# Where the volume's apps are (launcher(8)).
list(APPEND ATHANOR_DEVICE_ENTRIES etc/launcher/apps=${_repo}/system/launch/launcher/apps)
list(APPEND ATHANOR_DEVICE_FILES ${_repo}/system/launch/launcher/apps)
