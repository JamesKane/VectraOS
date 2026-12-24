#!/usr/bin/env bash
# devmgr's end while its disks are written (user/test/swift/EndSuite.swift, in the scratch image): a fault, an exit, and every way there is to ask for it,
# which are refused before the machine is rebooted. Two NVMe disks are at work, one slow and written raw, one a volume of fs's. At a fault and an exit the
# launcher resets the machine: devmgr's end is never said; at a fault it is first asked, for 5 s at most, to quiet its devices, and at an exit nothing is waited for. After each the slow disk's partition holds only what it held and
# what was written, the bytes outside it are as they were, vx fsck passes, and the next boot finds the volume sound.
#   check-ends.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)" || exit 1; trap 'rm -rf "${work:?}"' EXIT
log="$work/console.log"
fail() { echo "FAIL: $*"; tr -d '\r' <"$log" 2>/dev/null | grep -aE '^(sdtest|devmgr|fs|nvme|athanor: launcher): ' | tail -40; exit 1; }
"$vx" disk "$work/raw.img" 32M 'scratch:*:ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' >"$work/make.log" 2>&1 && "$vx" disk "$work/volume.img" 96M 'taisce:*:taisce' >>"$work/make.log" 2>&1 ||
  { cat "$work/make.log"; fail "vx disk"; }
cp "$work/raw.img" "$work/raw.before"
export ATHANOR_NVME="athanor-scratch=$work/raw.img,throttling.iops-total=8 athanor-scratch=$work/volume.img"
export ATHANOR_KEEP_LOG="$log" ATHANOR_EXPECT_EXIT=1
# The image with each step on its command line.
for s in fault exit kill full look; do
  cp -R "$esp" "$work/$s" || fail "a copy of the image"
  printf '%s sdtest.end=%s\n' "$(tr -d '\n' <"$esp/croi/cmdline")" "$s" >"$work/$s/croi/cmdline"
done
# boot STEP PATTERN...
boot() {
  local s="$1"; shift
  "$here/check-boot-uefi.sh" "$work/$s" "$edk2" "$cores" "^sdtest: the volume passed its check$" "$@" || fail "$s"
}
never() { ! tr -d '\r' <"$log" | grep -aqE -- "$1" || fail "$2"; }
# The raw disk's bytes, but for its writer's, are what they were.
ours() {
  cmp <(LC_ALL=C tr 'W' '\0' <"$work/raw.img") <(LC_ALL=C tr 'W' '\0' <"$work/raw.before") || fail "$1: the disk holds what its writer did not write"
  ! cmp -s "$work/raw.img" "$work/raw.before" || fail "$1: nothing was written"
  "$vx" fsck "$work/volume.img" </dev/null >"$work/fsck.log" 2>&1 || { cat "$work/fsck.log"; fail "$1: vx fsck"; }
}
quiet="devmgr: quiesced"; busy="^sdtest: two disks are being written$"; resets=": resetting the machine, which stops its devices$"
# An ordered reboot: devmgr has quieted the devices. Never ended.
orderly="^devmgr: quiesced$"
# After a reset nothing was quieted before, the person is told what may still run.
told="^athanor: launcher: a GPU's firmware may still be running after the reset: turn the power off before the next system starts$"

boot fault "$busy" "^athanor: launcher: devmgr faulted: " "^athanor: launcher: devmgr was in " "^athanor: launcher: the first crash record of this boot is on /data$" \
  "^athanor: launcher: devmgr can't go on$resets"
never "devmgr (exited|ended)|launcher: rebooting|refused the reset" "fault: the machine wasn't reset at the fault"; ours fault
boot look "^athanor: launcher: boot 2 of the volume: crash records go to /data/crash, 1 from earlier boots$" "$orderly" "^athanor: launcher: rebooting$"

boot exit "$busy" "^athanor: launcher: devmgr ended$resets" "$told"
never "$quiet|devmgr exited|launcher: rebooting|refused the reset" "exit: the machine wasn't reset at once"; ours exit
boot look "$orderly" "^athanor: launcher: rebooting$"

boot kill "$busy" "^athanor: launcher: devmgr: kill refused: it holds the hardware; reboot instead$" "^athanor: launcher: devmgr: restart refused: " "^sdtest: devmgr can't be ended$" \
  "^athanor: launcher: reboot: telling the services$" "$orderly" "^athanor: launcher: rebooting$"
never "devmgr (exited|ended)|^devmgr: [^ ]+: ended; " "kill: devmgr or a driver of its ended"; ours kill
boot look "$orderly" "^athanor: launcher: rebooting$"

# The machine has no kernel object left to make a session or a thread of: what the way down needs was made before. With 3200 MiB the
# kernel has about 12,800 signals, fewer than the 15,456 handles one program holds: it is the kernel that has no more, and says so. (With 3 GiB or less
# there is no RAM on arm64 where the kernel is linked, at 4 GiB.)
ATHANOR_MEMORY=3200M boot full "$busy" "^athanor: full: all [0-9]+ signals are in use " "^sdtest: the kernel has no signal left$" "^athanor: launcher: reboot: telling the services$" \
  "$orderly" "^athanor: launcher: rebooting$"
never "^athanor: launcher: .*(restarted$|didn't restart:)" "full: a service was started again on the way down"
never "holds all its [0-9]+ handles" "full: a program's handles ran out before the kernel's signals"
never "take its shutdown line|can't be told" "full: a service wasn't told"; ours full
boot look "$orderly" "^athanor: launcher: rebooting$"
echo "ok: devmgr's end resets the machine before its devices' memory is another's, and the disks are sound"
