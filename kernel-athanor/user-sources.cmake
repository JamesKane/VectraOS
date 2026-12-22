# The sources tools/build-user.sh compiles into the user programs: Athanor's own, and the shared trees (`mod` lines and Sys).
# A tree build-user.sh starts to use is added here, or a change to it doesn't rebuild the programs.
set(_shared_trees codecs/lib crypto/lib drivers/block/disk/lib drivers/block/lib drivers/block/nvme/lib
    drivers/block/virtio-blk/lib drivers/devmgr/pci drivers/host drivers/input/lib drivers/input/virtio-input/lib drivers/net/rge/lib
    drivers/serial/virtio-console/lib drivers/virtio/lib
    fs/fat32/lib fs/taisce/lib lib/bootslot/BootSlot lib/elf/Elf lib/ring/Ring services/9gate/p9 services/console/lib services/cpu/protocol
    services/fs/lib services/kbdfs/lib services/plumber/lib services/radharc/lib shell/about/app shell/deskbar/app shell/guide/app
    shell/guide/lib shell/inspector/app shell/notices/app shell/notices/lib shell/preferences/app shell/rc/lib shell/tracker/app
    shell/tracker/lib shell/vt/app shell/vt/core system/directives/lib system/fdio/lib system/fdio/native system/guide/lib system/install/lib system/ipc/runtime
    system/ipc/wire system/launch system/ld/lib system/ndb/lib system/node/lib system/settings/lib system/update/lib text ui user/lib/loader)
list(TRANSFORM _shared_trees REPLACE "(.+)" "${CMAKE_CURRENT_LIST_DIR}/../\\1/*.swift" OUTPUT_VARIABLE _shared_globs)
file(GLOB_RECURSE _user_sources CONFIGURE_DEPENDS ${CMAKE_CURRENT_LIST_DIR}/user/*.swift ${CMAKE_CURRENT_LIST_DIR}/user/*.c ${CMAKE_CURRENT_LIST_DIR}/user/*.S
     ${CMAKE_CURRENT_LIST_DIR}/../system/sys/abi/* ${CMAKE_CURRENT_LIST_DIR}/../system/sys/api/*
     ${CMAKE_CURRENT_LIST_DIR}/../system/sys/backend/native/* ${CMAKE_CURRENT_LIST_DIR}/../system/sys/backend/bare/* ${CMAKE_CURRENT_LIST_DIR}/kernel/include/athanor/abi.h
     ${CMAKE_CURRENT_LIST_DIR}/../user/include/croi/mmio.h ${_shared_globs})
list(FILTER _user_sources EXCLUDE REGEX "/tests/")
list(APPEND _user_sources ${CMAKE_CURRENT_LIST_DIR}/../system/ipc/tests/echo/Echo.swift)  # EchoLib: echod and its clients
