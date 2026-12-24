# The installed variant: the system the install variant carries (tools/check-install.sh). It serves its own ESP (`esp`), keeps its volume on the disk
# it is installed on and takes an update over the cpu link; no desktop. Included by both arches' files before the install variant.
set(_here ${CMAKE_CURRENT_LIST_DIR})
set(ATHANOR_INSTALLED_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_INSTALLED_ENTRIES EXCLUDE REGEX "^etc/manifests/|^lib/(fonts|theme)/")
set(_installed_manifests ${ATHANOR_DEVICE_ENTRIES})
list(FILTER _installed_manifests INCLUDE REGEX "^etc/manifests/")
list(APPEND ATHANOR_INSTALLED_ENTRIES ${_installed_manifests} etc/manifests/fs.manifest=${_here}/manifests/fs etc/manifests/bootfs.manifest=${_here}/manifests/bootfs
     etc/manifests/cpu.manifest=${_here}/manifests-test/cpu-installed etc/manifests/esp.manifest=${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest)
athanor_variant(installed ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_INSTALLED_ENTRIES}" ${_here}/manifests-test/cpu-installed
                ${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest)
set(ATHANOR_INSTALLED_BOOTFS ${CMAKE_BINARY_DIR}/athanor-installed-bootfs.img)
