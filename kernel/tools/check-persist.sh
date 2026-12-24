#!/usr/bin/env bash
# Two boots of the same ESP on one data disk: the first formats it and counts one boot in a file on the volume, the second mounts it and counts
# two. The crasher's faults of the first boot are kept on the volume as a record (/data/crash/1), which the
# second boot reads over the cpu link (ATHANOR_VX); its own is numbered on from there. Written for this tree. Correctness only. Same arguments as check-boot-uefi.sh without patterns:
#   check-persist.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
disk="$(mktemp)"; trap 'rm -f "$disk"' EXIT
truncate -s 16M "$disk"
export ATHANOR_DISK="$disk"
"$here/check-boot-uefi.sh" "$@" "^fs: /dev/sdF1/data: made a volume$" "^athanor: launcher: boot 1 of the volume: crash records go to /data/crash, 0 from earlier boots$" "^athanor: launcher: the first crash record of this boot is on /data$" || exit 1
ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD="cat /data/crash/1; ls /data/crash" ATHANOR_LINK_EXPECT="program=crasher" ATHANOR_LINK_ALSO="[registers]" ATHANOR_LINK_ALSO2="2" \
  "$here/check-boot-uefi.sh" "$@" "^fs: /dev/sdF1/data: mounted the volume$" "^athanor: launcher: boot 2 of the volume: crash records go to /data/crash, [1-9][0-9]* from earlier boots$" || exit 1
echo "ok: the volume and the crash records survived a reboot"
