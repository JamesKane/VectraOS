# The images vx boots by hand (vx-build(1), vx-remote(1)): `desktop`, the desktop a person uses, its services under their own manifests; and `cpu`,
# the services with a cpu server for the terminals build/<arch>/cpu/terminal names (vx writes it). They are made when asked for, not by a plain
# build. And `cputest`, the cpu image with a test's keys, which athanor-uefi-boot-cpu boots. Included by both arches' files after
# desktop-tests.cmake, whose lists it uses.
set(_s ${_repo}/services)
set(_node_entries ${_desktop_base})
list(FILTER _node_entries EXCLUDE REGEX "^etc/manifests/cpu\\.manifest=")
# Without the probes that userboot runs before the launcher (one waits for a key), and their images.
set(_kept ${_node_entries})
list(FILTER _kept INCLUDE REGEX "^athanor/(kernel\\.elf|userboot|launcher)=")
list(FILTER _node_entries EXCLUDE REGEX "^athanor/")
list(APPEND _node_entries ${_kept})
set(_node_files ${_man_index})
foreach(_m ndb/cs/cs ndb/dns/dns net/net factotum/factotum)
  get_filename_component(_name ${_m} NAME)
  list(APPEND _node_entries bin/${_name}=${_programs}/${_name} etc/manifests/${_name}.manifest=${_s}/${_m}.manifest)
  list(APPEND _node_files ${_programs}/${_name} ${_s}/${_m}.manifest)
endforeach()
list(REMOVE_DUPLICATES _node_entries)
# The manual is in these images, so the commands that read it are too.
foreach(_c man lookman sig)
  list(APPEND _node_entries bin/${_c}=${_programs}/commands)
endforeach()
# The clock, set through /svc/time/ctl or from a driver's.
list(APPEND _node_entries bin/time=${_programs}/time etc/manifests/time.manifest=${_s}/time/time.manifest)
list(APPEND _node_files ${_programs}/time ${_s}/time/time.manifest)
# drive(1), a user's input from a script, for a session on a desktop.
list(APPEND _node_entries bin/drive=${_programs}/drive)
list(APPEND _node_files ${_programs}/drive)
list(APPEND _node_entries ${_man_entries} lib/ndb/local=${_s}/ndb/db/local lib/ndb/common=${_s}/ndb/db/common)

set(_entries ${_node_entries} ${_icon_entries} lib/factotum/keys=${_s}/factotum/keys)
set(_files ${_node_files})
foreach(_m about/about guide/guide inspector/inspector notices/notices tracker/tracker deskbar/deskbar terminal/terminal
        preferences/prefs-appearance preferences/prefs-deskbar preferences/prefs-grants preferences/prefs-keyboard preferences/prefs-mouse)
  get_filename_component(_name ${_m} NAME)
  list(APPEND _entries etc/manifests/${_name}.manifest=${_repo}/shell/${_m}.manifest)
  list(APPEND _files ${_repo}/shell/${_m}.manifest)
endforeach()
set(ATHANOR_VARIANT_ALL "")
athanor_variant(desktop ${ATHANOR_KERNEL_IMAGE} "${_entries}" ${_files})

list(APPEND _node_entries bin/9gate=${_programs}/gate bin/swarm=${_programs}/swarm etc/manifests/9gate.manifest=${_s}/9gate/9gate/9gate.manifest
     etc/manifests/swarm.manifest=${_s}/swarm/swarm/swarm.manifest etc/manifests/cpu.manifest=${_s}/cpu/cpu.manifest)
list(APPEND _node_files ${_programs}/gate ${_programs}/swarm ${_s}/9gate/9gate/9gate.manifest ${_s}/swarm/swarm/swarm.manifest
     ${_s}/cpu/cpu.manifest)
# Programs pushed to /dev/bin run in place of the boot image's (launcher(8)).
list(APPEND _node_entries etc/launcher/push=${_repo}/system/launch/launcher/push)
list(APPEND _node_files ${_repo}/system/launch/launcher/push)
set(_terminal ${CMAKE_BINARY_DIR}/cpu/terminal)
if(NOT EXISTS ${_terminal})
  file(WRITE ${_terminal} "")
endif()
athanor_variant(cpu ${ATHANOR_KERNEL_IMAGE}
                "${_node_entries};lib/cpu/terminal=${_terminal};lib/factotum/keys=${_s}/factotum/keys" ${_node_files} ${_terminal})
set(ATHANOR_VARIANT_ALL ALL)

set(_run ${CMAKE_CURRENT_LIST_DIR}/tools/run.sh ${CROI_ARCH})
add_custom_target(run-desktop COMMAND ${_run} ${ATHANOR_DESKTOP_ESP} ${CROI_EDK2_DIR} ${CMAKE_BINARY_DIR}/run-desktop
                  DEPENDS athanor-desktop-esp USES_TERMINAL)
add_custom_target(run DEPENDS run-desktop)
add_custom_target(run-cpu COMMAND ${_run} ${ATHANOR_CPU_ESP} ${CROI_EDK2_DIR} ${CMAKE_BINARY_DIR}/run-cpu 17019:17019
                  DEPENDS athanor-cpu-esp USES_TERMINAL)

if(CROI_DEBUG AND ATHANOR_QEMU)
  set(_keys ${_s}/cpu/tests)
  # What devloop.sh installs from here, and the libraries one of them needs.
  croi_user_program(${_programs}/devloop1 PIE SYS SWIFT ${_repo}/sdk/tests/install/App.swift ${_repo}/sdk/tests/install/Version1.swift)
  croi_user_program(${_programs}/devloop2 PIE SYS SWIFT ${_repo}/sdk/tests/install/App.swift ${_repo}/sdk/tests/install/Version2.swift)
  set(_devloop)
  foreach(_p devloop1 devloop2 link-test link-stale liblinka.so liblinkb.so minimal-hot libminimalframe.so libminimalframe2.so libminimalframe3.so)
    list(APPEND _devloop ${_programs}/${_p})
  endforeach()
  athanor_variant(cputest ${ATHANOR_KERNEL_IMAGE}
                  "${_node_entries};lib/cpu/terminal=${_keys}/terminal.pub;lib/factotum/keys=${_keys}/node.keys;lib/liblinka.so=${_programs}/liblinka.so;lib/liblinkb.so=${_programs}/liblinkb.so"
                  ${_node_files} ${_devloop} ${_keys}/terminal.pub ${_keys}/node.keys)
  # A build pushed and restarted, a call out through the terminal, `net` restarted under the server, and `vx remote boot`.
  add_test(NAME athanor-uefi-boot-cpu
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-cpu.sh ${ATHANOR_CPUTEST_ESP} ${CROI_EDK2_DIR} 4 ${VX} ${_programs}/plumber)
  set_tests_properties(athanor-uefi-boot-cpu PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=240")
endif()
