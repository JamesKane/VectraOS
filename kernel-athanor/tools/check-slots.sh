#!/usr/bin/env bash
# update(8) and the boot slots on Athanor: an installed system (a disk made from the slots variant's ESP, as install-stick.sh makes a stick) is
# updated over the cpu link, in five boots of the one disk:
#   1. no slot record: `update` writes build 2 (the same system with another command line) into slot b on trial and the record that starts it;
#   2. slot b starts (the kernel prints build 2's command line) and the commit service makes it the good system;
#   3. a trial is staged and rolled back, then staged again with one try, its bootfs one that can't come up;
#   4. that trial starts and fails (no userboot in its bootfs);
#   5. the trial is out of tries: slot b, the good system, starts again and the record says the trial failed (read by `vx update --socket --slots`).
# Written for this tree. Correctness only.
#   check-slots.sh SLOTS-ESP-DIR EDK2-DIR CORES VX LOADER-NAME
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; loader="$5"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export LC_ALL=C
fail() { echo "FAIL: $*"; exit 1; }
disk="$work/disk.img"
"$here/../../tools/install-stick.sh" "$vx" "$esp" "$disk" 512M 256M >"$work/disk.log" 2>&1 || { tail -3 "$work/disk.log"; fail "the disk"; }
# The loader of an installed system lives in EFI/vectra (install(8)); the firmware boots the removable path, which stays.
"$vx" fat "$disk@esp" mkdir EFI/vectra || fail "mkdir EFI/vectra"
"$vx" fat "$disk@esp" put "$esp/EFI/BOOT/$loader" "EFI/vectra/$loader" || fail "the loader"
fix="$work/fix"; mkdir -p "$fix"
cp "$esp/croi/kernel.elf" "$fix/kernel.elf"; cp "$esp/croi/bootfs.img" "$fix/bootfs.img"; cp "$esp/EFI/BOOT/$loader" "$fix/loader.efi"
printf 'athanor.test=handoff athanor.answer=43' >"$fix/cmdline2"
"$vx" mkbootfs "$fix/empty.img" "x=$fix/cmdline2" >/dev/null || fail "an empty bootfs"
export ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$fix" ATHANOR_NO_DATA=1 ATHANOR_BOOT_IMAGE="$disk" ATHANOR_BOOT_SECONDS=120
T=/mnt/term/root
sys() { "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "$@"; }

# 1
ATHANOR_LINK_CMD="update --slots; update --tries 3 'kernel=$T/kernel.elf' 'bootfs=$T/bootfs.img' 'cmdline=$T/cmdline2' 'loader=$T/loader.efi'; update --slots" \
ATHANOR_LINK_EXPECT='update: passed: slot b written' ATHANOR_LINK_ALSO='running=a active=b good=a state=trial tries=3' \
  sys '^athanor: linkd: session ended$' || fail "1: the update did not pass"
# 2
ATHANOR_LINK_CMD="sleep 3; update --slots" ATHANOR_LINK_EXPECT='running=b active=b good=b state=committed' \
  sys '^athanor: cmdline 38 bytes: "athanor.test=handoff athanor.answer=43"$' '^athanor: linkd: session ended$' || fail "2: slot b did not start and commit"
# 3
ATHANOR_LINK_CMD="update --tries 3 'kernel=$T/kernel.elf' 'bootfs=$T/empty.img' 'cmdline=$T/cmdline2'; update --rollback; update --slots; update --tries 1 'kernel=$T/kernel.elf' 'bootfs=$T/empty.img' 'cmdline=$T/cmdline2'; update --slots" \
ATHANOR_LINK_EXPECT='the staged trial is cancelled' ATHANOR_LINK_ALSO='running=b active=a good=b state=trial tries=1' \
  sys '^athanor: linkd: session ended$' || fail "3: the trial was not staged and rolled back"
# 4
sys '^athanor: userboot: failed: not in bootfs$' || fail "4: the trial did not start"
# 5
ATHANOR_LINK_VXUPDATE="--slots" ATHANOR_LINK_EXPECT='running=b active=b good=b state=failed' \
  sys '^athanor: cmdline 38 bytes: "athanor.test=handoff athanor.answer=43"$' '^athanor: linkd: session ended$' || fail "5: the good system did not start again"
echo "ok: updated into slot b on trial, committed, a trial rolled back, one that couldn't come up fell back"
