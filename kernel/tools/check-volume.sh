#!/usr/bin/env bash
# The board's image whose NVMe driver may write one partition of a disk that holds other systems (volume.cmake, nvme(3)). The disks are laid out as the
# board's: one with a `taisce` partition that isn't the one named, and one with the volume among four other partitions; every byte outside that volume,
# the gaps too, is a pattern, but for the partition tables. A session writes much, fs is ended with writes under way, and a second boot reads what was
# made durable and writes again: outside the volume every byte is what it was, both copies of the table with it, and the volume is sound. Then three
# disks on which nothing may be written though the GUID is there: two partitions have it, or it holds something else, or nothing; none is changed.
# The ordinary image writes none of it either, nor does the dry one (DRY-ESP-DIR), which says what it would write. Correctness only.
#   check-volume.sh ESP-DIR EDK2-DIR CORES PLAIN-ESP-DIR DRY-ESP-DIR
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
vx="${ATHANOR_VX:?}"; esp="$1"; edk2="$2"; cores="$3"; plain="$4"; dry="$5"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
named=0be1a5c1-e4ef-11f1-9e3d-c0742bf94234; ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b
make() { "$vx" disk "$@" >>"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }; }
# fill FILE FIRST COUNT: a pattern over COUNT sectors from FIRST.
fill() { yes "another system's bytes $1 $2" | head -c $(($3 * 512)) | dd of="$1" bs=512 seek="$2" conv=notrunc 2>/dev/null; }
# outside FILE FIRST END: what lies before sector FIRST and from sector END.
outside() { { head -c $(($2 * 512)) "$1"; tail -c +$(($3 * 512 + 1)) "$1"; } | shasum -a 256; }

make "$work/crucial.img" 48M "esp:8M:$ufs" "taisce:16M" "rootfs:*:$ufs" --blank
fill "$work/crucial.img" 34 $((98304 - 34 - 33))
# abyssefi 8M, abyssroot 24M, vectrastore 4M, taisce 96M, vectraos-esp 8M, then free space: the volume is sectors 75776 to 272383.
make "$work/samsung.img" 160M "abyssefi:8M:$ufs" "abyssroot:24M:$ufs" "vectrastore:4M:$ufs" "taisce:96M:taisce:$named" "vectraos-esp:8M:$ufs"
first=75776; end=272384; sectors=327680
fill "$work/samsung.img" 34 $((first - 34)); fill "$work/samsung.img" $end $((sectors - 33 - end))
echo | "$vx" fsck "$work/samsung.img" >"$work/fsck.log" 2>&1 || { cat "$work/fsck.log"; echo "FAIL: the volume is not where the pattern was left out"; exit 1; }
cp "$work/crucial.img" "$work/crucial.before"; cp "$work/samsung.img" "$work/samsung.before"
before="$(outside "$work/samsung.img" $first $end)"
export ATHANOR_LINK_ROOT="$here/../tests/link-fixture"

# held WHEN: nothing outside the volume, and nothing of the other disk, changed.
held() {
  cmp "$work/crucial.img" "$work/crucial.before" || { echo "FAIL: $1: the other disk was written"; exit 1; }
  [ "$(outside "$work/samsung.img" $first $end)" = "$before" ] || { echo "FAIL: $1: the disk was written outside the volume"; exit 1; }
}
export ATHANOR_NVME="crucial=$work/crucial.img samsung=$work/samsung.img"
only='^nvme: [0-9a-f:]+\.0: of this disk only the partition taisce may be written, blocks 75776 to 272383$'

"$here/check-boot-uefi.sh" "$plain" "$edk2" "$cores" "^fs: passed over /dev/sdN0/taisce: read-only$" "^fs: passed over /dev/sdN1/taisce: read-only$" \
  "^nvme: .* serial samsung, .*, read-only, " || exit 1
cmp "$work/samsung.img" "$work/samsung.before" && cmp "$work/crucial.img" "$work/crucial.before" || { echo "FAIL: the ordinary image wrote an NVMe disk"; exit 1; }

# On a machine with no serial device for the cpu link, as the board is: the link's end must not end the run.
ATHANOR_KEEP_LOG="$work/dry.log" ATHANOR_NO_LINK=1 ATHANOR_EXPECT_EXIT=1 "$here/check-boot-uefi.sh" "$dry" "$edk2" "$cores" '^cpu: no /dev/serial0, no link$' '^volume-run: dry: passed$' '^athanor: launcher: rebooting$' '^nvme: [0-9a-f:]+\.0: of this disk only the partition taisce would be written, blocks 75776 to 272383 of 512 bytes; nothing is$' \
  '^nvme: [0-9a-f:]+\.0: it has not the partition that would be written; nothing is$' "^nvme: .* serial samsung, .*, read-only, " \
  "^fs: passed over /dev/sdN1/taisce: read-only$" "^fs: no volume on .*, so none is served$" || exit 1
cmp "$work/samsung.img" "$work/samsung.before" && cmp "$work/crucial.img" "$work/crucial.before" || { echo "FAIL: the dry image wrote an NVMe disk"; exit 1; }
! tr -d '\r' <"$work/dry.log" | grep -a "fs didn't take its shutdown line" || { echo "FAIL: without a volume, fs did not take its shutdown line"; exit 1; }

big=/bootfs/athanor/kernel.elf
synced='echo sync >/svc/fs/ctl; while(! ~ `{cat /svc/fs/status} *'"'sync done'"'*) sleep 1'
ATHANOR_LINK_CMD="cat /dev/sdN1/ctl; for(i in 1 2 3 4 5 6) cat $big >/data/a.\$i; $synced; echo first synced
disk /dev/sdN1 delete abyssroot; disk /dev/sdN1 name taisce mine; disk /dev/sdN1 create more esp 1M; for(f in data abyssroot vectraos-esp) dd -if $big -of /dev/sdN1/\$f -bs 4096 -count 64 -trunc 0; dd -if $big -of /dev/sdN0/taisce -bs 4096 -count 64 -trunc 0; echo edits tried
{ for(i in 1 2 3 4 5 6 7 8 9) cat $big >/data/b.\$i } &
sleep 1; echo kill fs >/svc/launcher/ctl; wait; while(! ls /data) sleep 1
for(i in 1 2 3) cat $big >/data/c.\$i; $synced; for(i in 1 6) { s=\`{cksum $big}; t=\`{cksum /data/a.\$i}; if(~ \$s(1) \$t(1)) echo a.\$i is whole }; echo session over" \
ATHANOR_LINK_EXPECT="session over" ATHANOR_LINK_ALSO="writable taisce" ATHANOR_LINK_ALSO2="a.6 is whole" ATHANOR_KEEP_LINK="$work/link.out" \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "$only" "^nvme: .* serial crucial, .*, read-only, " "^nvme: .* serial samsung, .*, read-only but for a partition, " \
  "^fs: passed over /dev/sdN0/taisce: read-only$" "2x:^fs: /dev/sdN1/taisce: mounted the volume$" "^cpu: session ended" || { cat "$work/link.out" 2>/dev/null; exit 1; }
[ "$(grep -c 'readonly 1' "$work/link.out")" = 1 ] || { echo "FAIL: the disk's ctl does not say it is read-only"; cat "$work/link.out"; exit 1; }
held "after the first boot"
! cmp -s "$work/samsung.img" "$work/samsung.before" || { echo "FAIL: the volume was not written"; exit 1; }

ATHANOR_LINK_CMD="for(f in a.1 a.2 a.3 a.4 a.5 a.6 c.1 c.2 c.3) { s=\`{cksum $big}; t=\`{cksum /data/\$f}; if(~ \$s(1) \$t(1)) echo \$f is whole }; rm /data/a.*; for(i in 1 2 3 4) cat $big >/data/d.\$i; $synced; echo second session over" \
ATHANOR_LINK_EXPECT="second session over" ATHANOR_KEEP_LINK="$work/link.out" \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "$only" "^fs: /dev/sdN1/taisce: mounted the volume$" "^cpu: session ended" || exit 1
[ "$(grep -c 'is whole' "$work/link.out")" = 9 ] || { cat "$work/link.out"; echo "FAIL: a file made durable was lost"; exit 1; }
held "after the second boot"
"$vx" fsck "$work/samsung.img" </dev/null || { echo "FAIL: vx fsck"; exit 1; }

make "$work/two.img" 48M "taisce:16M:taisce:$named" "again:16M:$ufs:$named"
make "$work/other.img" 32M "taisce:16M:taisce:$named" --blank; fill "$work/other.img" 2048 32768
make "$work/blank.img" 32M "taisce:16M:taisce:$named" --blank
for d in two other blank; do cp "$work/$d.img" "$work/$d.before"; done
ATHANOR_NVME="two=$work/two.img other=$work/other.img blank=$work/blank.img" \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "^nvme: .*: no partition may be written: two of its partitions have a GUID that may be written$" \
  "^fs: passed over /dev/sdN0/taisce: read-only$" "^fs: passed over /dev/sdN1/taisce: it holds something else$" "^fs: passed over /dev/sdN2/taisce: it is blank$" \
  "^fs: no volume on .*, so none is served$" || exit 1
for d in two other blank; do cmp "$work/$d.img" "$work/$d.before" || { echo "FAIL: the $d disk was written"; exit 1; }; done
echo "ok: of every NVMe disk only the volume named was written, through a crash and a reboot"
