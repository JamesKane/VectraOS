#!/usr/bin/env bash
# The disks' drivers (user/test/swift/SdSuite.swift): a virtio disk and three NVMe ones that the host makes, each with one partition, and
# a third virtio disk. QEMU keeps that one slow for `block` (two requests a second), and the third NVMe one for both (four), whose tests end a driver
# with requests in it; the memory it leaves is filled meanwhile with a mark (canary(3)) that must be on no disk afterwards. `block`: the nvme driver every image has writes neither of its disks; `scratch`: the
# build that may write the one of serial athanor-scratch does, and not the other, `locked`. What wasn't to be written holds afterwards, byte
# for byte, what it held.
#   check-block.sh ESP-DIR EDK2-DIR CORES VX block|scratch
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; build="$5"
basic=ebd0a0a2-b9e5-4433-87c0-68b6b72699c7
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
"$vx" disk "$work/virtio.img" 32M 'test:*:'$basic >"$work/make.log" 2>&1 && "$vx" disk "$work/scratch.img" 32M 'scratch:*:'$basic >>"$work/make.log" 2>&1 \
  && "$vx" disk "$work/slow.img" 32M 'test:8M:'$basic 'other:*:'$basic >>"$work/make.log" 2>&1 \
  && "$vx" disk "$work/late.img" 32M "$([ "$build" = scratch ] && echo scratch || echo test):*:$basic" >>"$work/make.log" 2>&1 \
  && "$vx" disk "$work/locked.img" 32M 'test:*:'$basic >>"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
for d in virtio scratch locked late; do cp "$work/$d.img" "$work/$d.before"; done
export ATHANOR_DISK2="$work/slow.img"
export ATHANOR_DISK="$work/virtio.img" ATHANOR_MEMORY=4G
late="$work/late.img,throttling.iops-total=4"
if [ "$build" = scratch ]; then
  written="virtio scratch late"; kept="locked"
  export ATHANOR_NVME="athanor-scratch=$work/scratch.img locked=$work/locked.img athanor-scratch=$late"
  how=("^nvme: .* serial athanor-scratch, .*, writable \(the scratch disk\), " "^sdtest: /dev/sdN0/scratch came back after its driver restarted$"
    "^devmgr: nvme-[0-9a-f:.]+: ended; its device was reset; .*pending$"
    "^sdtest: /dev/sdN2/scratch: its driver ended with writes in the device, and no other's memory was read$")
else
  written="virtio"; kept="scratch locked late"
  export ATHANOR_NVME="athanor-scratch=$work/scratch.img locked=$work/locked.img late=$late"
  export ATHANOR_DISK2_OPTS="throttling.iops-total=2"
  how=("^nvme: .* serial athanor-scratch, .*, read-only, " "^sdtest: /dev/sdN0 refused every write$"
    "^sdtest: /dev/sdF2/test: its driver ended with a call taken and a ring waited on, and both were answered by the next$"
    "^devmgr: nvme-[0-9a-f:.]+: ended; its device was reset; .*pending$"
    "^devmgr: virtio-blk-[0-9a-f:.]+: ended; the memory its device may use is kept until its next host is ready; it can't say whether a transaction is pending$"
    "^devmgr: virtio-blk-[0-9a-f:.]+: ready, but not well: an ended host's memory is still kept$"
    "^sdtest: /dev/sdN2/test: its driver ended with reads in the device, and no other's memory was written$"
    "^sdtest: /dev/sdF2/other: its driver ended with reads in the device, and no other's memory was written$"
    "^sdtest: /dev/sdF2/other: its driver ended with writes in the device, and no other's memory was read$")
fi
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
  "^virtio-blk: [0-9a-f:]+\.0, 65536 sectors of 512, .*MSI-X, 1 partition\(s\)$" "^devmgr: virtio-blk-[0-9a-f:.]+ is dev/sdF2$" "^devmgr: nvme-[0-9a-f:.]+ is dev/sdN1$" \
  "${how[@]}" "^nvme: .* serial locked, .*, read-only, " \
  "2x:^sdtest: /dev/sdN1 refused every write$" "^sdtest: /dev/sdF1/test came back after its driver restarted$" \
  "^swift: sd passed$" "^athanor: launcher: sdtest ended with 0$" \
  "^athanor: userboot: its domain ended \(reaped\), exit code 0, 0 threads left, 0 frames leaked$" || exit 1
for d in $kept; do cmp "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was written"; exit 1; }; done
for d in $written; do ! cmp -s "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was not written"; exit 1; }; done
for d in virtio scratch slow locked late; do ! LC_ALL=C grep -qaF CANARY! "$work/$d.img" || { echo "FAIL: another program's memory is on the $d disk"; exit 1; }; done
echo "ok: the disks' drivers write what they may, refuse what they may not, and come back"
