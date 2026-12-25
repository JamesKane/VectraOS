#!/bin/bash
# check-disk-writes.sh IMAGE_DIR
#
# Refuses an image that could write the board's NVMe disks, which hold the
# owner's volume and other systems. board-run.sh runs it on the very files
# it deploys. Exit 0: the image may go on the board. It is refused when
#  - its bootfs has a record that names a partition to write
#    (`write-partition`, driver(6)), or one to show (`show-partition`): the
#    volume images, which run only on the owner's yes; or
#  - it has an NVMe driver without the gate that refuses writes (nvme(3)):
#    an image of a tree from before the gate, whose driver writes any disk.
#
# On the owner's yes to one image, BOARD_MAY_WRITE is the SHA-256 of its
# croi/bootfs.img, which this prints. A rebuilt image needs a new yes. It
# lets a named partition pass, never a driver without the gate.
#
# It reads the records' text, which bootfs holds as it is. It says nothing
# of disks that are not NVMe (an SD card, a USB stick).
set -u
export LC_ALL=C
image=${1:?usage: check-disk-writes.sh IMAGE_DIR}
bootfs=$image/croi/bootfs.img
refuse() { echo "check-disk-writes: REFUSED: $*"; exit 1; }
[[ -f $bootfs && -r $bootfs && -s $bootfs ]] || refuse "no image at $bootfs"

# How many lines match; anything grep can't read is a refusal, not a zero.
count() {
  local n
  n=$(grep -acE "$1" "$bootfs")
  (($? <= 1)) && [[ $n =~ ^[0-9]+$ ]] || return 1
  echo "$n"
}
drivers=$(count '^[[:space:]]*driver[[:space:]]+nvme') || refuse "can't read $bootfs"
gates=$(count 'of this disk only the partition') || refuse "can't read $bootfs"
named=$(count '^[[:space:]]*(write|show)-partition[[:space:]]') || refuse "can't read $bootfs"
sum=$(shasum -a 256 "$bootfs" | cut -d' ' -f1)
[[ $sum =~ ^[0-9a-f]{64}$ ]] || refuse "can't hash $bootfs"

echo "check-disk-writes: $bootfs sha256 $sum"
((drivers == 0 || gates > 0)) ||
  refuse "its NVMe driver has no write gate: build the image from a current tree"
if ((named > 0)); then
  grep -aE '^[[:space:]]*(write|show)-partition[[:space:]]' "$bootfs" | cut -c1-80 | sort -u
  [[ ${BOARD_MAY_WRITE:-} == "$sum" ]] ||
    refuse "it names a partition of an NVMe disk; it runs only on the owner's yes, with BOARD_MAY_WRITE=$sum"
  echo "check-disk-writes: allowed by BOARD_MAY_WRITE"
  exit 0
fi
echo "check-disk-writes: it writes no NVMe disk"
