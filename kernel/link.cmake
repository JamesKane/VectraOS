# The cpu server (services/cpu), a program of every image with hardware, as devmgr's are.
# Included by both arches' files after devices.cmake.
croi_user_program(${_programs}/cpu PIE SYS IPC SWIFT ${_repo}/services/cpu/Main.swift)
list(APPEND ATHANOR_DEVICE_ENTRIES bin/cpu=${_programs}/cpu)
list(APPEND ATHANOR_DEVICE_FILES ${_programs}/cpu)
add_custom_target(athanor-link DEPENDS ${_programs}/cpu)
