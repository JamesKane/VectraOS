#!/usr/bin/env bash
# Two boots of the same ESP on one data disk: the first formats it and counts one boot in a file on the volume, the second mounts it and counts
# two. Written for this tree. Correctness only. Same arguments as check-boot-uefi.sh without patterns:
#   check-persist.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
disk="$(mktemp)"; trap 'rm -f "$disk"' EXIT
truncate -s 16M "$disk"
export ATHANOR_DISK="$disk"
"$here/check-boot-uefi.sh" "$@" "^athanor: taisced: formatted a blank disk, boot 1$" || exit 1
"$here/check-boot-uefi.sh" "$@" "^athanor: taisced: mounted the volume, boot 2$" || exit 1
echo "ok: the volume survived a reboot"
