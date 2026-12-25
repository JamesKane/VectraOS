# The desktop's boot tests: each of the desktop's own suites (their sources stay beside what they test) in an image of its own, holding the
# base system, the services the suite judges and the suite. Included by both arches' files where their tests are, after variant.cmake.
# Its caller sets ATHANOR_DESKTOP_KERNEL (the kernel's ELF).
set(_t ${CMAKE_CURRENT_LIST_DIR}/manifests-test)
set(_report ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift)
croi_user_module(KitSample UNMARKED SWIFT ui/kit/sample)
croi_user_program(${_programs}/chords PIE SYS IPC SWIFT ${_repo}/shell/chords/Main.swift ${_repo}/shell/chords/lib/ChordMap.swift)
croi_user_program(${_programs}/master-stack PIE SYS IPC SWIFT ${_repo}/shell/layouts/master-stack/Main.swift
  ${_repo}/shell/layouts/master-stack/lib/MasterStack.swift)
croi_user_program(${_programs}/drive PIE SYS IPC SWIFT ${_repo}/shell/drive/Main.swift ${_repo}/shell/drive/lib/Script.swift ${_repo}/shell/drive/lib/Png.swift)
croi_user_program(${_programs}/minimal PIE SYS IPC SWIFT ${_repo}/sdk/examples/minimal/Main.swift)
# The base image's services, without its own tests and the programs they start.
set(_desktop_base ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER _desktop_base EXCLUDE REGEX "^etc/manifests/(desktop-test|base-test|log-test|plumb-test|crasher|flaky|levels|levels-warn|wedge)\\.manifest=")
# The plumber with the volume, for its isfile and isdir.
list(TRANSFORM _desktop_base REPLACE "^etc/manifests/plumber\\.manifest=.*" "etc/manifests/plumber.manifest=${_t}/plumber")

#   athanor_desktop_suite(NAME SOURCE [SOURCES more...] [SECONDS n] [PROGRAMS p...] [MANIFESTS name[=file]...] [ENTRIES entry...] [FILES made...])
# Builds the suite bin/NAME-test from SOURCE and its image, and adds the test athanor-uefi-boot-NAME: the suite passes every check. PROGRAMS are
# bin/ entries beside the base's; MANIFESTS are files of manifests-test, NAME-test's added; LINES are patterns the console must also show.
# SECONDS caps the boot, and measures nothing. SOUND and GPU: a sound device and a virtio GPU
# (check-boot-uefi.sh's ATHANOR_SOUND and ATHANOR_GPU). CHECK: the script that boots it, if not that one.
function(athanor_desktop_suite name source)
  cmake_parse_arguments(D "" "SECONDS;SOUND;GPU;CHECK" "SOURCES;PROGRAMS;MANIFESTS;ENTRIES;FILES;LINES" ${ARGN})
  if(NOT D_SECONDS)
    set(D_SECONDS 180)
  endif()
  if(NOT D_CHECK)
    set(D_CHECK check-boot-uefi.sh)
  endif()
  set(program ${_programs}/${name}-test)
  set(sources ${D_SOURCES})
  list(TRANSFORM sources PREPEND ${_repo}/)
  croi_user_program(${program} PIE SYS IPC UNMARKED SWIFT ${_repo}/${source} ${sources} ${_report})
  set(entries ${_desktop_base} bin/${name}-test=${program} ${D_ENTRIES})
  set(files ${program} ${D_FILES})
  foreach(p ${D_PROGRAMS})
    list(APPEND entries bin/${p}=${_programs}/${p})
    list(APPEND files ${_programs}/${p})
  endforeach()
  foreach(m ${D_MANIFESTS} ${name}-test)
    string(REGEX REPLACE "=.*" "" service ${m})
    string(REGEX REPLACE ".*=" "" file ${m})
    list(APPEND entries etc/manifests/${service}.manifest=${_t}/${file})
    list(APPEND files ${_t}/${file})
  endforeach()
  athanor_variant(${name} ${ATHANOR_DESKTOP_KERNEL} "${entries}" ${files})
  string(TOUPPER ${name} upper)
  if(CROI_DEBUG)
    add_test(NAME athanor-uefi-boot-${name}
             COMMAND ${CMAKE_CURRENT_FUNCTION_LIST_DIR}/tools/${D_CHECK} ${ATHANOR_${upper}_ESP} ${CROI_EDK2_DIR} 4
                     "^${name}-test: passed \\([0-9]+ checks\\)$" ${D_LINES})
    set_tests_properties(athanor-uefi-boot-${name} PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=${D_SECONDS};ATHANOR_SOUND=${D_SOUND};ATHANOR_GPU=${D_GPU};ATHANOR_VX=${VX}")
  endif()
endfunction()

athanor_desktop_suite(workspaces shell/layouts/tests/native/Main.swift PROGRAMS chords master-stack drive
  MANIFESTS chords master-stack master-stack-next drive LINES "^drive: on workspace 2$" "^drive: done, 9 steps in [0-9]+ ms$")
athanor_desktop_suite(terminal shell/terminal/tests/native/Main.swift PROGRAMS crash-victim net cs dns factotum
  MANIFESTS net cs dns factotum=factotum-lock
  ENTRIES etc/manifests/terminal.manifest=${_repo}/shell/terminal/terminal.manifest lib/factotum/keys=${_repo}/services/factotum/keys
  lib/ndb/local=${_repo}/services/ndb/db/local lib/ndb/common=${_repo}/services/ndb/db/common)
if(CROI_DEBUG)
  # A network card, on a network that reaches nothing.
  set_property(TEST athanor-uefi-boot-terminal APPEND PROPERTY ENVIRONMENT "ATHANOR_NETDEV=user,id=net0,restrict=on")
endif()
athanor_desktop_suite(vt shell/vt/tests/native/Main.swift
  ENTRIES etc/manifests/terminal.manifest=${_repo}/shell/terminal/terminal.manifest)
athanor_desktop_suite(settings shell/preferences/tests/native/Main.swift MANIFESTS prefs-keyboard prefs-grants inspector about=about-tree)
athanor_desktop_suite(notices shell/notices/tests/native/Main.swift MANIFESTS notices)
# (The lock's test waits a minute for a lock without input: the audio service's runs beside it.)
athanor_desktop_suite(lock services/radharc/tests/lock/Main.swift SECONDS 240 SOUND virtio CHECK check-lock.sh PROGRAMS factotum audio-service-test
  MANIFESTS factotum=factotum-lock audio-service-test ENTRIES lib/factotum/keys=${_repo}/services/radharc/tests/lock/keys
  LINES "^audio-service-test: passed \\([0-9]+ checks\\)$")
set(_man_entries)
file(GLOB _pages CONFIGURE_DEPENDS ${_repo}/man/[0-9]/*)
foreach(_page ${_pages})
  file(RELATIVE_PATH _name ${_repo}/man ${_page})
  list(APPEND _man_entries lib/man/${_name}=${_page})
endforeach()
# Their index, which man(1), lookman(1) and sig(1) read.
set(_man_index ${CMAKE_BINARY_DIR}/athanor-man-index)
add_custom_command(OUTPUT ${_man_index}
  COMMAND ${VX} man --index ${_man_index}
  WORKING_DIRECTORY ${_repo}
  DEPENDS ${_pages} vx ${VX}
  COMMENT "Indexing the manual")
list(APPEND _man_entries lib/man/index=${_man_index})
athanor_desktop_suite(guide shell/guide/tests/native/Main.swift MANIFESTS guide ENTRIES ${_man_entries} FILES ${_man_index})
set(_icon_entries)
file(GLOB _icons CONFIGURE_DEPENDS ${_repo}/ui/icons/files/*.icon)
foreach(_icon ${_icons})
  get_filename_component(_name ${_icon} NAME)
  list(APPEND _icon_entries lib/icons/${_name}=${_icon})
endforeach()
athanor_desktop_suite(deskbar shell/deskbar/tests/native/Main.swift SOURCES shell/deskbar/tests/native/Menu.swift PROGRAMS minimal MANIFESTS notices deskbar=deskbar-alone minimal
  ENTRIES ${_icon_entries})
athanor_desktop_suite(tracker shell/tracker/tests/native/Main.swift MANIFESTS tracker
  LINES "^tracker: query Queries/Find [1-9][0-9]* matches$" "^tracker: query Queries/Find added arrival\\.md$")
athanor_desktop_suite(kit ui/kit/tests/native/Main.swift ENTRIES lib/kit/kit-sample.tsv=${_repo}/ui/kit/tests/kit-sample.tsv)
athanor_desktop_suite(display drivers/display/tests/native/Main.swift SOURCES drivers/display/tests/native/Images.swift GPU 2d)
# The console: with Radharc, which takes the screen from it, and in an image with none, where the log is on the screen.
athanor_desktop_suite(console services/console/tests/native/Main.swift)
set(_bootlog_entries ${_desktop_base})
list(FILTER _bootlog_entries EXCLUDE REGEX "^etc/manifests/radharc\\.manifest=|^bin/radharc=")
list(APPEND _bootlog_entries bin/console-test=${_programs}/console-test etc/manifests/console-test.manifest=${_t}/console-test-alone)
athanor_variant(bootlog ${ATHANOR_DESKTOP_KERNEL} "${_bootlog_entries}" ${_programs}/console-test ${_t}/console-test-alone)
if(CROI_DEBUG)
  add_test(NAME athanor-uefi-boot-bootlog
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_BOOTLOG_ESP} ${CROI_EDK2_DIR} 4 "^console-test: passed \\([0-9]+ checks\\)$")
  set_tests_properties(athanor-uefi-boot-bootlog PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=180;ATHANOR_VX=${VX}")
endif()
