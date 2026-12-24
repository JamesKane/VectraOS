# The names variant: the services beside the network stack that a node of a swarm runs, names (cs, dns), keys (factotum), 9P between nodes
# (9gate) and the swarm's file (swarm), over QEMU's virtio card, and namestest, which uses them. Included by both arches' files after
# programs.cmake, which makes the stack and the net variant.
set(_services ${PROJECT_SOURCE_DIR}/services)
croi_user_program(${_programs}/cs PIE SYS IPC SWIFT ${_services}/ndb/cs/Main.swift)
croi_user_program(${_programs}/dns PIE SYS IPC SWIFT ${_services}/ndb/dns/Main.swift)
croi_user_program(${_programs}/factotum PIE SYS IPC SWIFT ${_services}/factotum/Main.swift)
croi_user_program(${_programs}/gate PIE SYS IPC SWIFT ${_services}/9gate/9gate/Main.swift)  # bin/9gate: a module's name begins with no digit
croi_user_program(${_programs}/swarm PIE SYS IPC SWIFT ${_services}/swarm/swarm/Main.swift)
croi_user_program(${_programs}/namestest PIE SYS IPC SWIFT ${_suites}/NamesTest.swift ${_suites}/NamesSuite.swift ${_suites}/Check.swift)
set(_ndb ${_services}/ndb/db)
set(ATHANOR_NAMES_ENTRIES ${ATHANOR_NET_ENTRIES})
list(FILTER ATHANOR_NAMES_ENTRIES EXCLUDE REGEX "nettest")
list(APPEND ATHANOR_NAMES_ENTRIES bin/9gate=${_programs}/gate bin/t-tree=${_programs}/rctools
     lib/ndb/local=${_ndb}/local lib/ndb/common=${_ndb}/common lib/factotum/keys=${_services}/factotum/keys
     etc/manifests/bootfs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/bootfs etc/manifests/t-tree.manifest=${_manifests}/t-tree
     etc/manifests/9gate.manifest=${_manifests}/9gate etc/manifests/fs.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/fs)
set(_names_files ${_programs}/net ${_manifests}/net ${_programs}/gate ${_programs}/rctools ${_ndb}/local ${_ndb}/common ${_services}/factotum/keys
    ${_manifests}/t-tree ${_manifests}/9gate)
foreach(_p cs dns factotum swarm namestest)
  list(APPEND ATHANOR_NAMES_ENTRIES bin/${_p}=${_programs}/${_p} etc/manifests/${_p}.manifest=${_manifests}/${_p})
  list(APPEND _names_files ${_programs}/${_p} ${_manifests}/${_p})
endforeach()
athanor_variant(names ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_NAMES_ENTRIES}" ${_names_files})
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-names
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-names.sh ${ATHANOR_NAMES_ESP} ${CROI_EDK2_DIR} 4
                   "^swarm: listening on tcp!\\*!17020$" "^fs: /dev/sdF1/taisce: unlocked by the swarm member at tcp!10\\.0\\.2\\.100!17021$" "^swift: names passed$" "^athanor: launcher: namestest ended with 0$"
                   "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
  set_tests_properties(athanor-uefi-boot-names PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=90;ATHANOR_VX=${VX}")
endif()
