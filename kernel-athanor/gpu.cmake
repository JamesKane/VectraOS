# The GPU stack's boot: Loinnir's draw tests (loinnir(2)) through our Vulkan loader, the Venus client driver and virtio-gpu(3)'s 3D side, on the
# GPU of the machine QEMU runs on. The image is devmgr, what it runs and the test. QEMU needs a GL virtio GPU for it, which no Mac's has, so
# there is no ctest: tools/check-venus.sh runs it where there is one. Included by both arches' files after programs.cmake.
set(_repo ${PROJECT_SOURCE_DIR})
set(_manifests ${CMAKE_CURRENT_LIST_DIR}/manifests-test)
file(GLOB _loinnir_test CONFIGURE_DEPENDS ${_repo}/graphics/loinnir/tests/native/*.swift)
# (VulkanDriversNative: the loader calls its driver registry, which nothing imports.)
croi_user_program(${_programs}/loinnir-test PIE SYS IPC UNMARKED MODULES VulkanDriversNative SWIFT ${_loinnir_test}
  ${_repo}/graphics/loinnir/tests/native/generated/LoinnirShaders.swift
  ${_repo}/user/test/native/Check.swift ${_repo}/user/test/report/Report.swift
  INCLUDES ${_repo}/graphics/vulkan/c/include ${_repo}/graphics/venus/c/include)
set(ATHANOR_VENUS_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_VENUS_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
list(APPEND ATHANOR_VENUS_ENTRIES ${_device_manifests} bin/loinnir-test=${_programs}/loinnir-test
     etc/manifests/loinnir-test.manifest=${_manifests}/loinnir-test)
athanor_variant(venus ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_VENUS_ENTRIES}" ${_programs}/loinnir-test ${_manifests}/loinnir-test)
