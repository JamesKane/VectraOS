#!/usr/bin/env bash
# disk(1) on another system's disk, over the cpu link: the host makes a disk (`vx disk`) with a table of three partitions of types that aren't ours
# and free space after them; the guest, with that disk as its third (sdF2), lists it, makes `taisce` in the rest, names it while it is
# open (the table is written, and read again only once it is closed), and deletes it. A size past the free space, a name in use and a partition that is
# not there are refused, and change nothing. The other partitions' entries and bytes are what they were. Written for this tree. Correctness only. Arguments as check-boot-uefi.sh without patterns, then the vx
# binary:  check-disk.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
"$vx" disk "$work/other.img" 256M efi:64M:esp basic:64M:ebd0a0a2-b9e5-4433-87c0-68b6b72699c7 ufs:16M:516e7cb6-6ecf-11d6-8ff8-00022d09712b >"$work/make.log" 2>&1 \
  || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }
table() { dd if="$work/other.img" bs=512 skip=2 count=32 status=none; }
dd if=/dev/urandom of="$work/bytes" bs=1048576 count=144 status=none
dd if="$work/bytes" of="$work/other.img" bs=1048576 seek=1 conv=notrunc status=none
table >"$work/table"
export ATHANOR_DISK2="$work/other.img" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture"
d=/dev/sdF2
export ATHANOR_LINK_CMD="disk $d; disk $d create taisce taisce rest; { disk $d name taisce volume; ls $d } <$d/taisce; echo closed; echo reread >$d/ctl; ls $d; disk $d create big taisce 900G; disk $d create volume taisce 1M; disk $d delete nothing; disk $d delete volume; ls $d; echo done"
export ATHANOR_LINK_EXPECT='part 4 taisce 296960 524254 '
export ATHANOR_LINK_ALSO='while a partition is open'
export ATHANOR_LINK_ALSO2='deleted part 4 taisce 296960 524254 116375040 volume'
export ATHANOR_KEEP_LINK="$work/link.out"
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^cpu: session ended' || exit 1
fail() { echo "FAIL: $1"; cat "$work/link.out"; exit 1; }
sed '/^closed$/,$d' "$work/link.out" | grep -q '/taisce$' || fail "the partition that is open is not served by its old name"
after="$(sed '1,/^closed$/d' "$work/link.out")"
grep -q '/volume$' <<<"$after" || fail "it is not served by its new name once closed"
[ "$(grep -c '/volume$' <<<"$after")" = 1 ] || fail "it is still served once deleted"
for said in "partition named 'volume' already" "no partition"; do grep -qi "$said" <<<"$after" || fail "no refusal says '$said'"; done
[ "$(grep -c '^disk: ' <<<"$after")" -ge 3 ] || fail "three requests were not refused"
table | cmp -s - "$work/table" || fail "the table is not what it was"
dd if="$work/other.img" bs=1048576 skip=1 count=144 status=none | cmp -s - "$work/bytes" || fail "the other partitions' bytes changed"
echo "ok: disk made, named and deleted a partition beside another system's three, and refused what it should"
