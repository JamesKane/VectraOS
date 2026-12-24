# Tier 1 (cmake/Tier1.cmake: C, C++ and full Swift by the *-vectraos toolchain), where it is asked for: its runtime and standard library take a
# quarter of an hour to build, and only the everyday image takes more of it than its own two (everyday-apps.cmake: glmark2, vkmark). Those two: full Swift's own checks, and gl-test (gl-test(8)) on the desktop, which
# needs a GPU that renders (tools/check-venus.sh). Included by both arches' files after gpu.cmake.
#   cmake --preset arm64 -B build/tier1-arm64 -DATHANOR_TIER1=ON && cmake --build build/tier1-arm64 --target athanor-swift-esp athanor-gl-esp
option(ATHANOR_TIER1 "Build tier 1's programs with the *-vectraos toolchain" OFF)
if(ATHANOR_TIER1)
  include(${PROJECT_SOURCE_DIR}/cmake/Tier1.cmake)
  croi_tier1(_tier1_entries _tier1_files)
  if(NOT _tier1_files)
    message(FATAL_ERROR "tier 1: no toolchain at .cache/toolchain (tools/toolchain/README.md)")
  endif()
  set(_t1 ${CMAKE_BINARY_DIR}/tier1)
  # The Swift runtime's libraries, and those of the system that gl-test's chain names.
  set(_swift_libs)
  foreach(_n swiftCore swift_Builtin_float swiftSynchronization swift_Concurrency swift_RegexParser swift_StringProcessing swiftRegexBuilder
          swiftObservation swiftVectraOSLibc swiftSwiftOnoneSupport)
    list(APPEND _swift_libs ${_t1}/shared/lib${_n}.so)
  endforeach()
  get_property(_gl_libs GLOBAL PROPERTY CROI_TIER1_GLES)
  foreach(_n SysABI Loader Ring Sys TraceFormat Trace IPCWire IPC Node Directives Codecs Fs Settings)
    list(APPEND _gl_libs ${_t1}/lib/lib${_n}.so)
  endforeach()
  list(REMOVE_DUPLICATES _gl_libs)
  function(athanor_tier1_libraries entries)
    foreach(_so ${ARGN})
      get_filename_component(_n ${_so} NAME)
      list(APPEND ${entries} lib/${_n}=${_so})
    endforeach()
    set(${entries} "${${entries}}" PARENT_SCOPE)
  endfunction()

  set(_swift_entries ${ATHANOR_BOOTFS_ENTRIES})
  list(FILTER _swift_entries EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
  athanor_tier1_libraries(_swift_entries ${_swift_libs})
  foreach(_p swift-hello swift-async)
    list(APPEND _swift_entries bin/${_p}=${_t1}/${_p} etc/manifests/${_p}.manifest=${_manifests}/${_p})
  endforeach()
  athanor_variant(swift ${ATHANOR_KERNEL_IMAGE} "${_swift_entries}" ${_swift_libs} ${_t1}/swift-hello ${_t1}/swift-async
                  ${_manifests}/swift-hello ${_manifests}/swift-async)

  set(_gl_entries ${ATHANOR_BOOTFS_ENTRIES})
  list(FILTER _gl_entries EXCLUDE REGEX "^etc/manifests/(desktop-test|base-test|log-test|plumb-test|crasher|flaky|levels|levels-warn|wedge)\\.manifest=")
  athanor_tier1_libraries(_gl_entries ${_swift_libs} ${_gl_libs})
  list(APPEND _gl_entries bin/gl-test=${_t1}/gl-test etc/manifests/gl-test.manifest=${_manifests}/gl-test)
  athanor_variant(gl ${ATHANOR_KERNEL_IMAGE} "${_gl_entries}" ${_swift_libs} ${_gl_libs} ${_t1}/gl-test ${_manifests}/gl-test)
  # What glmark2 and vkmark are bound to: the Swift runtime with Foundation, and the libraries of the system and the GPU.
  get_property(_mark_libs GLOBAL PROPERTY CROI_TIER1_SHARED)
  list(FILTER _mark_libs EXCLUDE REGEX "^lib/lib(Kit.*|.*App|Rc|Commands|Guide.*|Terminal.*|Tracker|Notices)\\.so=")
  set(_mark_swift ${_swift_libs})
  foreach(_n _FoundationCShims _FoundationCollections FoundationEssentials)
    list(APPEND _mark_swift ${_t1}/shared/lib${_n}.so)
  endforeach()
  athanor_tier1_libraries(_mark_libs ${_mark_swift})
  list(REMOVE_DUPLICATES _mark_libs)
  # Each on the desktop, for a GPU that renders (tools/check-venus.sh ... glmark2-test, vkmark-test): one short scene, and a run without an end
  # whose window is asked to close (user/test/swift/MarkTest.swift).
  croi_user_program(${_programs}/marktest PIE SYS IPC SWIFT ${_repo}/user/test/swift/MarkTest.swift ${_repo}/user/test/swift/BoardGPU.swift ${_repo}/drivers/gpu/mali/lib/Farewell.swift)
  foreach(_a glmark2 vkmark)
    string(TOUPPER ${_a} _upper)
    get_property(_program GLOBAL PROPERTY CROI_TIER1_${_upper})
    get_property(_data GLOBAL PROPERTY CROI_TIER1_${_upper}_DATA)
    if(_program)
      get_filename_component(_name ${_program} NAME)
      set(_mark_entries ${ATHANOR_BOOTFS_ENTRIES})
      list(FILTER _mark_entries EXCLUDE REGEX "^etc/manifests/(desktop-test|base-test|log-test|plumb-test|crasher|flaky|levels|levels-warn|wedge)\\.manifest=")
      list(APPEND _mark_entries ${_mark_libs} bin/${_name}=${_program} ${_data} bin/marktest=${_programs}/marktest)
      foreach(_m ${_a} ${_a}-forever ${_a}-test)
        list(APPEND _mark_entries etc/manifests/${_m}.manifest=${_manifests}/${_m})
      endforeach()
      athanor_variant(${_a} ${ATHANOR_KERNEL_IMAGE} "${_mark_entries}")
    endif()
  endforeach()
  if(ATHANOR_QEMU)
    add_test(NAME athanor-uefi-boot-swift
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_SWIFT_ESP} ${CROI_EDK2_DIR} 4
                     "^swift-hello: passed$" "^swift-async: passed$" "^athanor: launcher: swift-async ended with 0$")
    set_tests_properties(athanor-uefi-boot-swift PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=120")
    # Without a GPU that renders: gl-test and its libraries load and bind, and EGL finds none.
    add_test(NAME athanor-uefi-boot-gl
             COMMAND ${CMAKE_CURRENT_LIST_DIR}/tools/check-boot-uefi.sh ${ATHANOR_GL_ESP} ${CROI_EDK2_DIR} 4
                     "^gles: no GPU: " "^athanor: launcher: gl-test ended with 1$")
    set_tests_properties(athanor-uefi-boot-gl PROPERTIES ENVIRONMENT "ATHANOR_ARCH=${CROI_ARCH};ATHANOR_BOOT_SECONDS=180;ATHANOR_GPU=2d")
  endif()
endif()
