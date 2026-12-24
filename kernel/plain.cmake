# The plain variant: the base image's services with a cpu link, without its test programs and the kernel's probes. The tests that work over the link, or on
# the volume, boot it. Included by both arches' files after the base bootfs's entries.
set(ATHANOR_PLAIN_ENTRIES ${ATHANOR_BOOTFS_ENTRIES})
list(FILTER ATHANOR_PLAIN_ENTRIES EXCLUDE REGEX "^etc/manifests/(desktop-test|base-test|log-test|plumb-test|flaky|levels|levels-warn|wedge)\\.manifest=")
athanor_variant(plain ${ATHANOR_KERNEL_IMAGE} "${ATHANOR_PLAIN_ENTRIES}")
set(ATHANOR_PLAIN_BOOTFS ${CMAKE_BINARY_DIR}/athanor-plain-bootfs.img)
include(${CMAKE_CURRENT_LIST_DIR}/volume.cmake)
