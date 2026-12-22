#!/usr/bin/env bash
# The disks' drivers (user/test/swift/SdSuite.swift): a virtio disk and two NVMe ones that the host makes, each with one partition. The nvme
# driver is started with `scratch`, so it may write the one of serial athanor-scratch; the other, `locked`, holds afterwards, byte for byte,
# what it held.
#   check-block.sh BLOCK-ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
basic=ebd0a0a2-b9e5-4433-87c0-68b6b72699c7
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
"$vx" disk "$work/virtio.img" 32M 'test:*:'$basic >"$work/make.log" 2>&1 && "$vx" disk "$work/scratch.img" 32M 'scratch:*:'$basic >>"$work/make.log" 2>&1 \
  && "$vx" disk "$work/locked.img" 32M 'test:*:'$basic >>"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
for d in virtio scratch locked; do cp "$work/$d.img" "$work/$d.before"; done
export ATHANOR_DISK="$work/virtio.img" ATHANOR_NVME="athanor-scratch=$work/scratch.img locked=$work/locked.img"
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
  "^virtio-blk: sdF1: [0-9a-f]+:[0-9a-f]+\.0, 65536 sectors of 512, .*MSI-X, 1 partition\(s\)$" \
  "^nvme: sdN0: .* serial athanor-scratch, .*, writable \(the scratch disk\), " "^nvme: sdN1: .* serial locked, .*, read-only, " \
  "2x:^sdtest: /dev/sdN1 refused every write$" "^sdtest: /dev/sdF1/test came back after its driver restarted$" \
  "^sdtest: /dev/sdN0/scratch came back after its driver restarted$" \
  "^swift: sd passed$" "^athanor: launcher: sdtest ended with 0$" \
  "^athanor: userboot: its domain ended \(reaped\), exit code 0, 0 threads left, 0 frames leaked$" || exit 1
cmp "$work/locked.img" "$work/locked.before" || { echo "FAIL: the read-only disk was written"; exit 1; }
for d in virtio scratch; do ! cmp -s "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was not written"; exit 1; }; done
echo "ok: the disks' drivers write what they may, refuse what they may not, and come back"
