# The shell in the system's form (cmake/CroiUser.cmake): rc, and what it runs, which are its programs (bin/NAME) and scripts. Included by both
# arches' files after devices.cmake and before the base bootfs, whose entries it adds to: ATHANOR_SHELL_ENTRIES in every image that runs rc,
# ATHANOR_SHELL_FILES for its DEPENDS.
set(_repo ${PROJECT_SOURCE_DIR})
set(_programs ${CMAKE_BINARY_DIR}/programs)
set(_athanor ${CMAKE_CURRENT_LIST_DIR}/user)
croi_user_module(Commands SWIFT shell/commands/lib)
# The stand-in installer's volume over a disk file.
croi_user_module(Fat32Disk UNMARKED SWIFT kernel-athanor/user/fat32disk)

set(_rc ${_repo}/shell/rc)
croi_user_program(${_programs}/rc PIE SYS IPC UNMARKED STACK 1048576 SWIFT ${_rc}/Main.swift ${_rc}/native/System.swift ${_rc}/native/Terminal.swift)
croi_user_program(${_programs}/commands PIE SYS IPC SWIFT ${_repo}/shell/commands/Main.swift)
croi_user_program(${_programs}/disk PIE SYS IPC SWIFT ${_repo}/drivers/block/disk/Main.swift)
croi_user_program(${_programs}/install PIE SYS IPC UNMARKED SWIFT ${_athanor}/programs/install/Main.swift ${_athanor}/programs/install/Installer.swift)
croi_user_program(${_programs}/update PIE SYS IPC UNMARKED SWIFT ${_athanor}/programs/update/Main.swift ${_athanor}/programs/update/Update.swift)
croi_user_program(${_programs}/ringtest PIE SYS IPC UNMARKED SWIFT ${_athanor}/programs/ringtest/Main.swift)

set(ATHANOR_SHELL_ENTRIES)
set(ATHANOR_SHELL_FILES)
foreach(_p rc commands disk install update ringtest)
  list(APPEND ATHANOR_SHELL_FILES ${_programs}/${_p})
endforeach()
foreach(_p rc disk install update ringtest)
  list(APPEND ATHANOR_SHELL_ENTRIES bin/${_p}=${_programs}/${_p})
endforeach()
# One program under each command's name. (Its ps and kill are proc(4)'s, which no image has yet: the scripts' are the launcher's. Its man, lookman and
# sig read the manual, which no image holds.)
foreach(_c ls cat mkdir rm mv cp touch sleep plumb dd cksum date)
  list(APPEND ATHANOR_SHELL_ENTRIES bin/${_c}=${_programs}/commands)
endforeach()
foreach(_s kill log poweroff ps reboot restart start trace warmboot)
  list(APPEND ATHANOR_SHELL_ENTRIES bin/${_s}=${_repo}/shell/scripts/${_s})
  list(APPEND ATHANOR_SHELL_FILES ${_repo}/shell/scripts/${_s})
endforeach()
# What the base test's glob over mounts reads.
foreach(_t alpha beta)
  list(APPEND ATHANOR_SHELL_ENTRIES etc/test/${_t}/status=${CMAKE_CURRENT_LIST_DIR}/scripts/${_t})
endforeach()
add_custom_target(athanor-shell DEPENDS ${ATHANOR_SHELL_FILES})
