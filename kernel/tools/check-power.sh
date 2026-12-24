#!/usr/bin/env bash
# Power over the cpu link, on a data disk with a partition table: the host makes the disk (`vx disk`, one Taisce partition), the guest's first boot
# writes a file to /data and reboots, the second reads it back, reads what power(8) says, and
# tells it of a zone at 99 C whose critical trip is 98 C, so that it turns the machine off through the launcher's Shut down; QEMU (-no-reboot) must end by itself each time. Afterwards the host
# checks the volume (`vx fsck`): clean, with nothing lost to the stops. Written for this tree. Correctness only.
#   check-power.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
disk="$work/data.img"
"$vx" disk "$disk" 64M 'taisce:*' >"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
export ATHANOR_DISK="$disk" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_EXPECT_EXIT=1
ATHANOR_LINK_CMD='echo athanor-power-one > /data/power.txt; mkdir /data/power; cp /mnt/term/root/hello.txt /data/power/hello.txt; reboot' \
ATHANOR_LINK_EXPECT='' \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^fs: /dev/sdF1/taisce: mounted the volume$' '^athanor: launcher: boot 1 of the volume: ' 'athanor: launcher: rebooting$' || exit 1
ATHANOR_LINK_CMD='cat /data/power.txt; cat /data/power/hello.txt; cat /svc/power/status; echo test-zone 99 98 >/svc/power/ctl; sleep 60' ATHANOR_LINK_ENDS=1 ATHANOR_LINK_EXPECT='athanor-power-one' ATHANOR_LINK_ALSO='from-the-terminal' ATHANOR_LINK_ALSO2='no thermal zones' \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^fs: /dev/sdF1/taisce: mounted the volume$' '^athanor: launcher: boot 2 of the volume: ' '^power: powering off: test at 99.0 C' 'athanor: launcher: powering off$' || exit 1
"$vx" fsck "$disk" >"$work/fsck.log" 2>&1 || { echo "FAIL: vx fsck: $(tail -3 "$work/fsck.log")"; exit 1; }
cat "$work/fsck.log"
echo "ok: a file written before a reboot was there after it, and the volume is clean after a critical zone turned the machine off"
