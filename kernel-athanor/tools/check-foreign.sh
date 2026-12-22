#!/usr/bin/env bash
# fs(4) makes no volume over something it doesn't know, though it may write the disk and is told to make one: a boot with a data disk whose `taisce`
# partition holds bytes that aren't a volume's, none of them in its first 512 KiB, and one with a disk without partitions that holds such bytes at
# its end alone. fs passes each over and says why, serves none, the services that mount /data don't hold up the launch, and each disk holds, byte for
# byte, what it held. Correctness only.
#   check-foreign.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
"$vx" disk "$work/part.img" 64M 'taisce:*' --blank >"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
printf 'another file system' | dd of="$work/part.img" bs=1 seek=$((1048576 + 524288)) conv=notrunc status=none
truncate -s 16M "$work/whole.img"
printf 'another table' | dd of="$work/whole.img" bs=1 seek=$((16777216 - 512)) conv=notrunc status=none
for d in part whole; do
  cp "$work/$d.img" "$work/$d.before"
  name=taisce; [ "$d" = part ] || name=data
  ATHANOR_DISK="$work/$d.img" "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
    "^fs: passed over /dev/sdF1/$name: it holds something else$" "^fs: no volume on .*, so none is served$" \
    "^athanor: linkd: ready$" "^athanor: launcher: radharc answers$" || exit 1
  cmp "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was written"; exit 1; }
done
echo "ok: neither disk that holds something else was made a volume, or written"
