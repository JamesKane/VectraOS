# The audio boots: the sound drivers (virtio-snd(3), hda(3)) with their test, once over QEMU's virtio sound device and once over its HD Audio
# controller, both on a silent backend that takes and gives frames at the device's rate. The image is devmgr, what it runs and the test. The
# audio service (audio(4)) is in the desktop, and its test in the lock suite's boot (desktop-tests.cmake). Included by both arches' files after
# programs.cmake.
set(_repo ${PROJECT_SOURCE_DIR})
set(_manifests ${CMAKE_CURRENT_LIST_DIR}/manifests-test)
set(_report ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift)
croi_user_program(${_programs}/audio-test PIE SYS IPC UNMARKED SWIFT ${_repo}/drivers/audio/virtio-snd/tests/native/Main.swift ${_report})
croi_user_program(${_programs}/audio-service-test PIE SYS IPC UNMARKED SWIFT ${_repo}/services/audio/tests/native/Main.swift ${_report})
function(athanor_audio_boot name test)
  set(entries ${ATHANOR_BOOTFS_ENTRIES})
  list(FILTER entries EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
  list(APPEND entries ${_device_manifests} bin/${test}=${_programs}/${test} etc/manifests/${test}.manifest=${_manifests}/${test})
  set(files ${_programs}/${test} ${_manifests}/${test})
  foreach(m ${ARGN})
    list(APPEND entries etc/manifests/${m}.manifest=${_manifests}/${m})
    list(APPEND files ${_manifests}/${m})
  endforeach()
  athanor_variant(${name} ${ATHANOR_KERNEL_IMAGE} "${entries}" ${files})
  string(TOUPPER ${name} upper)
  if(ATHANOR_QEMU)
    foreach(sound virtio hda)
      set(stopped "")
      if(sound STREQUAL "hda")
        set(stopped "^hda: told to stop: its streams and command rings are stopped$")
      endif()
      set(boot athanor-uefi-boot-${name}-${sound})
      add_test(NAME ${boot}
               COMMAND ${CMAKE_CURRENT_FUNCTION_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_${upper}_ESP} ${CROI_EDK2_DIR} 4
                       "^${test}: passed \\([0-9]+ checks\\)$" "^athanor: launcher: ${test} ended with 0$" ${stopped}
                       "^athanor: userboot: its domain ended \\(reaped\\), exit code 0, 0 threads left, 0 frames leaked$")
      set_tests_properties(${boot} PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_SOUND=${sound}")
    endforeach()
  endif()
endfunction()
athanor_audio_boot(audio audio-test)

# The tone variant, for a board: the reboot image with a tone played on the first sound device before it reboots (user/test/swift/ToneTest.swift).
croi_user_program(${_programs}/tonetest PIE SYS IPC SWIFT ${CMAKE_CURRENT_LIST_DIR}/../user/test/swift/ToneTest.swift)
set(_tone_entries ${ATHANOR_REBOOT_ENTRIES})
list(FILTER _tone_entries EXCLUDE REGEX "^etc/manifests/base-test[.]manifest=")
list(APPEND _tone_entries bin/tonetest=${_programs}/tonetest etc/manifests/base-test.manifest=${_manifests}/tone)
athanor_variant(tone ${ATHANOR_KERNEL_IMAGE} "${_tone_entries}" ${_programs}/tonetest ${_programs}/net ${_programs}/nettest ${_manifests}/tone)
if(ATHANOR_QEMU)
  add_test(NAME athanor-uefi-boot-tone
           COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_TONE_ESP} ${CROI_EDK2_DIR} 4 "^tonetest: played ")
  set_tests_properties(athanor-uefi-boot-tone PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120;ATHANOR_SOUND=hda")
endif()
