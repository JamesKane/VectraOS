# The shell in the system's form (cmake/CroiUser.cmake): rc, and what it runs, which are its programs (bin/NAME) and scripts; the plumber and
# the console. Included by both arches' files after devices.cmake and before the base bootfs, whose entries it adds to: ATHANOR_SHELL_ENTRIES in every image that runs rc,
# ATHANOR_SHELL_FILES for its DEPENDS.
set(_repo ${PROJECT_SOURCE_DIR})
set(_programs ${CMAKE_BINARY_DIR}/programs)
set(_athanor ${CMAKE_CURRENT_LIST_DIR}/user)
croi_user_module(Commands SWIFT shell/commands/lib)

set(_rc ${_repo}/shell/rc)
croi_user_program(${_programs}/rc PIE SYS IPC UNMARKED STACK 1048576 SWIFT ${_rc}/Main.swift ${_rc}/native/System.swift ${_rc}/native/Terminal.swift)
croi_user_program(${_programs}/commands PIE SYS IPC SWIFT ${_repo}/shell/commands/Main.swift)
croi_user_program(${_programs}/disk PIE SYS IPC SWIFT ${_repo}/drivers/block/disk/Main.swift)
croi_user_program(${_programs}/install PIE SYS IPC SWIFT ${_repo}/system/install/Main.swift ${_repo}/system/install/Installer.swift)
croi_user_program(${_programs}/update PIE SYS IPC SWIFT ${_repo}/system/update/Main.swift)
croi_user_program(${_programs}/plumber PIE SYS IPC SWIFT ${_repo}/services/plumber/Main.swift)
croi_user_program(${_programs}/console PIE SYS IPC SWIFT ${_repo}/services/console/Main.swift)
# crash-victim(8), for the images whose tests crash a program.
croi_user_program(${_programs}/crash-victim PIE SYS IPC SWIFT ${_repo}/services/crashd/victim/Main.swift)
# log-test(8), which two services run, and wedge(8), for the stuck boot: in the base image.
croi_user_program(${_programs}/log-test PIE SYS IPC SWIFT ${_repo}/system/launch/tests/native/LogTest.swift)
croi_user_program(${_programs}/wedge PIE SYS SWIFT ${_repo}/services/board-test/wedge/Main.swift)
croi_user_program(${_programs}/ringtest PIE SYS IPC UNMARKED SWIFT ${_athanor}/programs/ringtest/Main.swift)

set(ATHANOR_SHELL_ENTRIES)
set(ATHANOR_SHELL_FILES)
foreach(_p rc commands disk install update plumber console crash-victim ringtest log-test wedge)
  list(APPEND ATHANOR_SHELL_FILES ${_programs}/${_p})
endforeach()
foreach(_p rc disk install update plumber console ringtest)
  list(APPEND ATHANOR_SHELL_ENTRIES bin/${_p}=${_programs}/${_p})
endforeach()
# One program under each command's name. (Its man, lookman and sig read the manual: run.cmake's images, which hold it, have them.)
foreach(_c ls cat mkdir rm mv cp touch sleep plumb dd cksum date ps kill)
  list(APPEND ATHANOR_SHELL_ENTRIES bin/${_c}=${_programs}/commands)
endforeach()
foreach(_s log poweroff reboot restart start trace warmboot)
  list(APPEND ATHANOR_SHELL_ENTRIES bin/${_s}=${_repo}/shell/scripts/${_s})
  list(APPEND ATHANOR_SHELL_FILES ${_repo}/shell/scripts/${_s})
endforeach()
# What the base test's glob over mounts reads.
foreach(_t alpha beta)
  list(APPEND ATHANOR_SHELL_ENTRIES etc/test/${_t}/status=${CMAKE_CURRENT_LIST_DIR}/scripts/${_t})
endforeach()
add_custom_target(athanor-shell DEPENDS ${ATHANOR_SHELL_FILES})
