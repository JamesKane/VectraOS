#!/usr/bin/env bash
# The volume image's own run (volume-run(8)), as a board makes it: no session and nobody to ask, each boot ended by the guest's own restart. The disks are
# laid out as the board's, the volume holding another boot's file. `count`, the deadline, an image with no step, `files` over two boots, and `files` with the
# machine ended at each of several lines, then booted until it is done. After every boot the bytes outside the volume are what they were, vx fsck passes
# after each that ended by itself, and at the end the other file is whole and the program's directory is gone. An encrypted volume last: the deadline waits
# for its passphrase. A machine ended here loses what the guest had not written, not what a disk's own cache would lose. Correctness only.
#   check-volume-run.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
vx="${ATHANOR_VX:?}"; esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
named=0be1a5c1-e4ef-11f1-9e3d-c0742bf94234; ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b
first=75776; end=272384; sectors=327680; disk="$work/samsung.img"; log="$work/console.log"
fail() { echo "FAIL: $*"; tr -d '\r' <"$log" 2>/dev/null | grep -aE '^(volume-run|fs|nvme|athanor: launcher): ' | tail -40; exit 1; }
fill() { yes "another system's bytes $1 $2" | head -c $(($3 * 512)) | dd of="$1" bs=512 seek="$2" conv=notrunc 2>/dev/null; }
outside() { { head -c $((first * 512)) "$disk"; tail -c +$((end * 512 + 1)) "$disk"; } | shasum -a 256; }
layout() { rm -f "$disk"; "$vx" disk "$disk" 160M "abyssefi:8M:$ufs" "abyssroot:24M:$ufs" "vectrastore:4M:$ufs" "taisce:96M:taisce:$named" "vectraos-esp:8M:$ufs" "$@" >"$work/make.log" 2>&1 ||
    { cat "$work/make.log"; fail "vx disk"; }
  fill "$disk" 34 $((first - 34)); fill "$disk" $end $((sectors - 33 - end)); before="$(outside)"; }
held() { [ "$(outside)" = "$before" ] || fail "$1: the disk was written outside the volume"; cmp -s "$work/crucial.img" "$work/crucial.before" || fail "$1: the other disk was written"; }
sound() { "$vx" fsck "$disk" <"$work/words" >"$work/fsck.log" 2>&1 || { cat "$work/fsck.log"; fail "$1: vx fsck"; }; }
"$vx" disk "$work/crucial.img" 48M "esp:8M:$ufs" "taisce:16M" "rootfs:*:$ufs" --blank >"$work/make.log" 2>&1 || { cat "$work/make.log"; exit 1; }
fill "$work/crucial.img" 34 $((98304 - 34 - 33)); cp "$work/crucial.img" "$work/crucial.before"
: >"$work/words"
export ATHANOR_NVME="crucial=$work/crucial.img samsung=$disk" ATHANOR_KEEP_LOG="$log"
for s in count files wait; do "$here/volume-step.sh" "$esp" "$work/$s" "$s" || exit 1; done
"$here/volume-step.sh" "$esp" "$work/late" wait volume-run.seconds=3 || exit 1
# ended STEP WHAT PATTERN...: a boot that restarts by itself, on a machine with no serial device for the cpu link, as a board is. The verdict, fs's commit,
# the devices' stop and the restart are on the console in that order.
ended() {
  local s="$1" what="$2"; shift 2
  ATHANOR_NO_LINK="${nolink-1}" ATHANOR_EXPECT_EXIT=1 "$here/check-boot-uefi.sh" "$work/$s" "$edk2" "$cores" "$@" "^athanor: launcher: reboot: telling the services$" "^devmgr: quiesced$" \
    "^athanor: launcher: rebooting$" || fail "$what"
  ! tr -d '\r' <"$log" | grep -aq "didn't take its shutdown line" || fail "$what: a service did not take its shutdown line"
  inorder "$what" "^volume-run: ([a-z]+: passed|FAILED: out of time)" "^athanor: launcher: reboot: telling the services$" "^fs: committed, txg " "^devmgr: quiesced$" "^athanor: launcher: rebooting$"
  held "$what"; sound "$what"; echo "ok: $what"
}
# inorder WHAT PATTERN...: the last line of each pattern comes after the last of the one before.
inorder() {
  local what="$1" was=0 at p; shift
  for p in "$@"; do
    at="$(tr -d '\r' <"$log" | grep -anE -- "$p" | tail -1 | sed "s/:.*//")"
    [ -n "$at" ] && [ "$at" -gt "$was" ] || fail "$what: \"$p\" is not on the console, or not after what comes before it"
    was="$at"
  done
}
said() { tr -d '\r' <"$log" | grep -aEq -- "$1"; }

layout
# A session puts another's file there first; the image names no step, so the program does nothing.
ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD='cat /bootfs/athanor/kernel.elf >/data/theirs; echo sync >/svc/fs/ctl; ls /data; cksum /data/theirs; echo session over' \
  ATHANOR_LINK_EXPECT="session over" ATHANOR_KEEP_LINK="$work/theirs.out" \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "^volume-run: no step is named .*: nothing is done$" "^cpu: session ended" || fail "no step"
! grep -q volume-run "$work/theirs.out" || fail "with no step the program made its directory"
held "no step"; sound "no step"; echo "ok: with no step nothing is done"
sum="$(grep '/data/theirs$' "$work/theirs.out" | tail -1)"; [ -n "$sum" ] || fail "no checksum of the other file"

ended count "count" "^volume-run: disk: writable taisce 75776 272383$" "^volume-run: fs: check passed, " "^volume-run: count: passed$"
n="$(tr -d '\r' <"$log" | sed -n 's/^athanor: launcher: boot \([0-9]*\) of the volume.*/\1/p')"
said "^volume-run: /data/boot-count is $n, which the launcher wrote" && [ "$n" = 2 ] || fail "count: the launcher counted boot '$n'"
! said "^volume-run: (writing|making|removing) " || fail "count: the program wrote"

ended late "the deadline" "^volume-run: FAILED: out of time, 3 s, at: waiting for the deadline"

ended files "files, first boot" "^volume-run: files: durable; the next boot looks for them$" "^volume-run: files: passed$"
ended files "files, second boot" "^volume-run: files: all 5 are what an earlier boot wrote$" "^volume-run: files: the write after the last sync is there: the restart kept it$" \
  "^volume-run: files: removed, and nothing else was touched$" "^volume-run: files: passed$"

again="^volume-run: files: durable; the next boot looks for them$"; gone="^volume-run: files: removed, and nothing else was touched$"
# cut DOING:FILE NEXT...: a boot ended where the program holds, before it does that; then one that ends by itself and has NEXT.
cut() {
  local at="$1"; shift; rm -rf "$work/hold"; "$here/volume-step.sh" "$esp" "$work/hold" files "volume-run.hold=$at" || exit 1
  "$here/check-boot-uefi.sh" "$work/hold" "$edk2" "$cores" "^volume-run: held$" >"$work/cut.log" 2>&1 || { cat "$work/cut.log"; fail "cut at $at: it did not hold there"; }
  held "cut at $at"; ended files "files, after a cut at $at" "$@"
}
redone="^volume-run: files: an earlier boot was cut before they were durable: they are written again$"
found="^volume-run: files: all 5 are what an earlier boot wrote$"; rest="^volume-run: files: an earlier boot was cut as it removed them: the rest goes$"
cut making: "$again"
cut reading:3 "$found" "$gone"
# Ended before the sync: the volume may or may not have committed the directory by itself, so the next boot begins again or anew.
cut writing:5 "$again"
cut writing:removing "$found" "$gone"
cut writing:complete "$redone" "$again"
cut removing:3 "$rest" "$gone"
cut writing:last "$found" "^volume-run: files: the write after the last sync isn't there: that boot was cut$" "$gone"
ended files "files, written" "$again"
cut removing:complete "$rest" "$gone"
# And one ended with its largest file under way, wherever that is.
"$here/check-boot-uefi.sh" "$work/files" "$edk2" "$cores" "^volume-run: writing /data/volume-run/5$" >"$work/cut.log" 2>&1 || { cat "$work/cut.log"; fail "the cut as a file is written: its line did not come"; }
held "a cut as a file is written"; ended files "files, after a cut as a file is written" "^volume-run: files: passed$"
! said "$again" || ended files "files, removed" "$gone"

ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD='ls /data; cksum /data/theirs; echo session over' ATHANOR_LINK_EXPECT="session over" ATHANOR_KEEP_LINK="$work/last.out" \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "^cpu: session ended" || fail "the last boot"
grep -Fxq -- "$sum" "$work/last.out" || { cat "$work/last.out"; fail "the other file is not whole"; }
! grep -q volume-run "$work/last.out" || fail "the program's directory is still there"
held "the last boot"; sound "the last boot"

# An encrypted volume, with a deadline shorter than the wait for its passphrase: a session looks at the clock's 8 seconds before it unlocks it.
echo "open sesame" >"$work/words"; layout --encrypt <"$work/words"; "$here/volume-step.sh" "$esp" "$work/locked" count volume-run.seconds=7 || exit 1
ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_AFTER="^volume-run: waiting for the volume's passphrase" ATHANOR_LINK_ENDS=1 \
  ATHANOR_LINK_CMD='sleep 8; echo unlock open sesame >/svc/fs/ctl; echo unlocked' ATHANOR_LINK_EXPECT="unlocked" nolink="" \
  ended locked "an encrypted volume" "^volume-run: waiting for the volume's passphrase, for as long as it takes$" "^volume-run: the volume is unlocked$" "^volume-run: count: passed$"
echo "ok: the volume's own run writes its directory and the boot count, ends by itself, and is finished after a power cut"
