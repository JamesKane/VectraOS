#!/usr/bin/env bash
# The kill image (user/test/swift/KillTest.swift), a board's, under QEMU: two NVMe disks, whose function has a reset, a USB controller and virtio's
# devices, which have none. Each PCI driver is killed once and the next works; the machine reboots, and the disks hold what they held.
#   check-kill.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
for d in one two; do
  "$vx" disk "$work/$d.img" 128M 'test:*:ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' >"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
  cp "$work/$d.img" "$work/$d.before"
done
export ATHANOR_NVME="one=$work/one.img two=$work/two.img" ATHANOR_NETDEV=user,id=net0 ATHANOR_USB=1 ATHANOR_EXPECT_EXIT=1
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
  "2x:^devmgr: nvme-[0-9a-f:.]+: ended; its device was reset; .*pending" "^devmgr: xhci-[0-9a-f:.]+: ended; the memory .* ready; .*pending" \
  "^devmgr: virtio-net-[0-9a-f:.]+: ended; the memory .* ready; it can't say whether a transaction is pending$" \
  "2x:^killtest: nvme-[0-9a-f:.]+: killed with 8 at work, and the next one works; no memory is kept$" \
  "^killtest: virtio-net-[0-9a-f:.]+: killed with 2 at work, and the next one works; no memory is kept$" \
  "^killtest: xhci-[0-9a-f:.]+: killed with 0 at work, and the next one works; no memory is kept$" \
  "^killtest: [0-9]+ drivers killed, 0 of them badly$" "athanor: launcher: rebooting$" || exit 1
for d in one two; do cmp "$work/$d.img" "$work/$d.before" || { echo "FAIL: disk $d was written"; exit 1; }; done
echo "ok: every PCI driver was killed at work, and the next one works"
