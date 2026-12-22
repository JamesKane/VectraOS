#!/usr/bin/env bash
# disk(1) on another system's disk, over the cpu link: the host makes a disk (`vx disk`) with a table of three partitions of types that aren't ours
# and free space after them; the guest, with that disk as its third (sdF2), lists it, makes `taisce` in the rest, names, lists and deletes it again, and
# the other partitions are what they were. Then the disks' driver is ended under the data volume, which goes on with the one started after it. Written for this tree. Correctness only. Arguments as check-boot-uefi.sh without patterns, then the vx
# binary:  check-disk.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
"$vx" disk "$work/other.img" 256M efi:64M:esp basic:64M:ebd0a0a2-b9e5-4433-87c0-68b6b72699c7 ufs:16M:516e7cb6-6ecf-11d6-8ff8-00022d09712b >"$work/make.log" 2>&1 \
  || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
export ATHANOR_DISK2="$work/other.img" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture"
export ATHANOR_LINK_CMD='disk /dev/sdF2; disk /dev/sdF2 create taisce taisce rest; disk /dev/sdF2 name taisce volume; ls /dev/sdF2; disk /dev/sdF2 delete volume; ls /dev/sdF2; echo kept-over-a-restart >/data/kept; echo kill virtio-blk >/svc/launcher/ctl; cat /data/kept; echo made-after-it >/data/made; cat /data/made'
export ATHANOR_LINK_EXPECT='part 4 taisce 296960 524254 '
export ATHANOR_LINK_ALSO='deleted part 4 taisce'
export ATHANOR_LINK_ALSO2='made-after-it'
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: launcher: virtio-blk exited [0-9]+, restarted$' '^athanor: linkd: session ended$' || exit 1
echo "ok: disk made, named and deleted a partition beside another system's three, and /data went on over its driver's restart"
