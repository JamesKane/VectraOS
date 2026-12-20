#!/usr/bin/env bash
# Two boots of the same ESP on one data disk: the first formats it and counts one boot in a file on the volume, the second mounts it and counts
# two. The crasher's faults of the first boot are kept on the volume (/data/crash), and the second boot's launcher lists them, with their
# registers, in its `crash` node, which the second boot reads over the cpu link (ATHANOR_VX). Written for this tree. Correctness only. Same arguments as check-boot-uefi.sh without patterns:
#   check-persist.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
disk="$(mktemp)"; trap 'rm -f "$disk"' EXIT
truncate -s 16M "$disk"
export ATHANOR_DISK="$disk"
"$here/check-boot-uefi.sh" "$@" "^athanor: taisced: formatted a blank disk, boot 1$" "^athanor: launcher: the first crash record of this boot is on /data$" || exit 1
ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD="cat /svc/launcher/crash" ATHANOR_LINK_EXPECT="boot 1" ATHANOR_LINK_ALSO="registers " \
  "$here/check-boot-uefi.sh" "$@" "^athanor: taisced: mounted the volume, boot 2$" "^athanor: launcher: crash records go to /data/crash, [1-9][0-9]* from earlier boots$" || exit 1
echo "ok: the volume and the crash records survived a reboot"
