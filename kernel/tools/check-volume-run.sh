#!/usr/bin/env bash
# The volume image's own run (volume-run(8)), as a board makes it: no session and nobody to ask, each boot ended by the guest's own restart. The disks are
# laid out as the board's. After every boot the bytes outside the volume are what they were, and vx fsck passes after each that ended by itself. The parts,
# each on disks of its own:
#   run           the volume holds another boot's file; an image with no step; `open`, after which the whole disk is what it was; the deadline; `files`
#                 over two boots; then the other file is whole, nothing else is on the volume, and the directory is gone
#   cut-writing   `files` with the machine ended as it writes or reads, then booted until it is done
#   cut-removing  the same as it says it is complete and as it removes, on a volume with another boot's file, which stays whole
#   cut-between   the same between the two, after the last sync; and an encrypted volume, whose passphrase the deadline waits for
# A machine ended here loses what the guest had not written, not what a disk's own cache would lose. Correctness only.
#   check-volume-run.sh PART ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
vx="${ATHANOR_VX:?}"; part="$1"; esp="$2"; edk2="$3"; cores="$4"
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
for s in open files wait; do "$here/volume-step.sh" "$esp" "$work/$s" "$s" || exit 1; done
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

# theirs: a session puts another's file there; the image names no step, so the program does nothing. whole: that file is what it was, and is all there is.
theirs() {
  ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD='cat /bootfs/athanor/kernel.elf >/data/theirs; echo sync >/svc/fs/ctl; ls /data; cksum /data/theirs; echo session over' \
    ATHANOR_LINK_EXPECT="session over" ATHANOR_KEEP_LINK="$work/theirs.out" \
    "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "^volume-run: no step is named .*: nothing is done$" "^cpu: session ended" || fail "no step"
  held "no step"; sound "no step"; echo "ok: with no step nothing is done"
  sum="$(grep '/data/theirs$' "$work/theirs.out" | tail -1)"; [ -n "$sum" ] || fail "no checksum of the other file"
  only theirs.out "with no step"
}
# only OUT WHEN: of the names the session listed, `theirs` is the only one: neither the program nor any service of the image left another.
only() { local n; n="$(grep -a '^/data/' "$work/$1" | sort -u)"; [ "$n" = /data/theirs ] || { cat "$work/$1"; fail "$2: the volume holds more than the other file"; }; }
whole() {
  ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD='ls /data; cksum /data/theirs; echo session over' ATHANOR_LINK_EXPECT="session over" ATHANOR_KEEP_LINK="$work/last.out" \
    "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "^cpu: session ended" || fail "the last boot"
  grep -Fxq -- "$sum" "$work/last.out" || { cat "$work/last.out"; fail "the other file is not whole"; }
  only last.out "at the end"; held "the last boot"; sound "the last boot"
}
# cut DOING:FILE NEXT...: a boot ended where the program holds, before it does that; then one that ends by itself and has NEXT.
cut() {
  local at="$1"; shift; rm -rf "$work/hold"; "$here/volume-step.sh" "$esp" "$work/hold" files "volume-run.hold=$at" || exit 1
  "$here/check-boot-uefi.sh" "$work/hold" "$edk2" "$cores" "^volume-run: held$" >"$work/cut.log" 2>&1 || { cat "$work/cut.log"; fail "cut at $at: it did not hold there"; }
  held "cut at $at"; ended files "files, after a cut at $at" "$@"
}
again="^volume-run: files: durable; the next boot looks for them$"; gone="^volume-run: files: removed, and nothing else was touched$"
redone="^volume-run: files: an earlier boot was cut before they were durable: they are written again$"
found="^volume-run: files: all 5 are what an earlier boot wrote$"; rest="^volume-run: files: an earlier boot was cut as it removed them: the rest goes$"

case "$part" in
run)
  layout; theirs
  cp "$disk" "$work/samsung.before"
  ended open "open" "^volume-run: disk: writable taisce 75776 272383$" "^volume-run: fs: check passed, " "^volume-run: open: passed$"
  ! said "^volume-run: (writing|making|removing) " || fail "open: the program wrote"
  cmp "$disk" "$work/samsung.before" || fail "open: the volume was written"
  echo "ok: a boot that opens the volume leaves every byte of the disk"
  ended late "the deadline" "^volume-run: FAILED: out of time, 3 s, at: waiting for the deadline"
  cmp "$disk" "$work/samsung.before" || fail "the deadline: the volume was written"
  ended files "files, first boot" "$again" "^volume-run: files: passed$"
  ended files "files, second boot" "$found" "^volume-run: files: the write after the last sync is there: the restart kept it$" "$gone" "^volume-run: files: passed$"
  whole ;;
cut-writing)
  layout
  # Ended before the sync: the volume may or may not have committed the directory by itself, so the next boot begins again or anew.
  cut writing:5 "$again"
  cut reading:3 "$found" "$gone"
  # And one ended with its largest file under way, wherever that is.
  "$here/check-boot-uefi.sh" "$work/files" "$edk2" "$cores" "^volume-run: writing /data/volume-run/5$" >"$work/cut.log" 2>&1 || { cat "$work/cut.log"; fail "the cut as a file is written: its line did not come"; }
  held "a cut as a file is written"; ended files "files, after a cut as a file is written" "^volume-run: files: passed$" ;;
cut-removing)
  layout; theirs
  cut writing:complete "$redone" "$again"
  cut removing:3 "$rest" "$gone"
  ended files "files, written" "$again"
  cut removing:complete "$rest" "$gone"
  whole ;;
cut-between)
  layout
  cut making: "$again"
  cut writing:removing "$found" "$gone"
  cut writing:last "$found" "^volume-run: files: the write after the last sync isn't there: that boot was cut$" "$gone"
  # The deadline is shorter than the wait for the passphrase: a session looks at the clock's 8 seconds before it unlocks it.
  echo "open sesame" >"$work/words"; layout --encrypt <"$work/words"; "$here/volume-step.sh" "$esp" "$work/locked" open volume-run.seconds=7 || exit 1
  ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_AFTER="^volume-run: waiting for the volume's passphrase" ATHANOR_LINK_ENDS=1 \
    ATHANOR_LINK_CMD='sleep 8; echo unlock open sesame >/svc/fs/ctl; echo unlocked' ATHANOR_LINK_EXPECT="unlocked" nolink="" \
    ended locked "an encrypted volume" "^volume-run: waiting for the volume's passphrase, for as long as it takes$" "^volume-run: the volume is unlocked$" "^volume-run: open: passed$" ;;
*) echo "check-volume-run.sh: no part '$part'"; exit 1 ;;
esac
echo "ok: $part"
