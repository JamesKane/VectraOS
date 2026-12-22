#!/usr/bin/env bash
# fs(4) makes no volume over something it doesn't know, though it may write the disk and is told to make one: a boot with a data disk whose `taisce`
# partition holds bytes that aren't a volume's, none of them in its first 512 KiB, and one with a disk without partitions that holds such bytes at
# its end alone. fs passes each over and says why, serves none, the services that mount /data don't hold up the launch, a session's calls on /data fail, and each disk holds, byte for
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
# A volume whose trees are lost: it is found, can't be mounted, and is served as none is.
"$vx" disk "$work/damaged.img" 64M 'taisce:*' >"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
dd if=/dev/urandom of="$work/damaged.img" bs=1048576 seek=2 count=20 conv=notrunc status=none
for d in part whole damaged; do
  cp "$work/$d.img" "$work/$d.before"
  name=taisce; [ "$d" = part ] || name=data
  says=("^fs: passed over /dev/sdF1/$name: it holds something else$" "^fs: no volume on .*, so none is served$")
  [ "$d" != damaged ] || says=("^fs: /dev/sdF1/taisce: (can't mount|no volume): ")
  ATHANOR_DISK="$work/$d.img" ATHANOR_VX="$vx" ATHANOR_LINK_CMD='ls /data || echo no files; touch /data/new || echo not made; echo asked' ATHANOR_LINK_EXPECT="no files" \
    ATHANOR_LINK_ALSO="not made" "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
    "${says[@]}" \
    "^cpu: ready on /dev/serial0$" "^athanor: launcher: radharc answers$" || exit 1
  cmp "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was written"; exit 1; }
done
echo "ok: a disk that holds something else, or a damaged volume, was neither served nor written, and /data said so"
