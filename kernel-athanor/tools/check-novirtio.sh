#!/usr/bin/env bash
# The board's image on a machine without QEMU's devices, as a board is: booted from an NVMe disk, with three more, and no edu, virtio or RTL8126.
# Each probe of an absent device says it skipped, and the image reaches the launcher's reboot. Its nvme driver writes no disk: not the one of
# serial athanor-scratch either, which other images may. Of the three disks one holds a Taisce volume, one an empty partition named `taisce` and
# one something else; taisced passes over each, serves no /data, and all three hold, byte for byte, what they held.
#   check-novirtio.sh REBOOT-ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
basic=ebd0a0a2-b9e5-4433-87c0-68b6b72699c7
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
"$vx" disk "$work/volume.img" 64M 'taisce:*' >"$work/make.log" 2>&1 && "$vx" disk "$work/blank.img" 64M 'taisce:*' --blank >>"$work/make.log" 2>&1 \
  && "$vx" disk "$work/other.img" 8M 'scratch:*:'$basic >>"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
for d in volume blank other; do cp "$work/$d.img" "$work/$d.before"; done
export ATHANOR_NO_VIRTIO=1 ATHANOR_EXPECT_EXIT=1
export ATHANOR_NVME="other-system=$work/volume.img new-disk=$work/blank.img athanor-scratch=$work/other.img"
disk='[0-9a-f]+:[0-9a-f]+\.0, QEMU NVMe Ctrl, serial'
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
  "^athanor: hwprobe: skipped, no edu$" "^athanor: inputprobe: skipped, no virtio-input$" "^athanor: rgeprobe: skipped, no rtl8126$" \
  "^rge: no device$" "^virtio-blk: no device$" "^nettest: rebooting$" \
  "^nvme: sdN0: $disk athanor-esp, .*, read-only, " "^nvme: sdN1: $disk other-system, .* 131072 sectors of 512, read-only, .*, 1 partition\(s\)$" \
  "^nvme: sdN2: $disk new-disk, .* 131072 sectors of 512, read-only, .*, 1 partition\(s\)$" \
  "^nvme: sdN3: $disk athanor-scratch, .* 16384 sectors of 512, read-only, .*, MSI-X, 1 partition\(s\)$" \
  "^athanor: taisced: passed over /dev/sdN0: read-only$" "^athanor: taisced: passed over /dev/sdN1: read-only$" \
  "^athanor: taisced: passed over /dev/sdN2: read-only$" "^athanor: taisced: passed over /dev/sdN3: read-only$" \
  "^athanor: taisced: no disk, /data is not served$" \
  "^athanor: userboot: hardware: [0-9]+ probes handed their devices alone, each grant severed at its end; 1 probe held the root lease \(hwprobe\)$" \
  "^athanor: launcher: rebooting$" || exit 1
for d in volume blank other; do cmp "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was written"; exit 1; }; done
echo "ok: four read-only NVMe disks: none chosen for /data, none changed"
