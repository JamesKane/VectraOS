#!/usr/bin/env bash
# install(8) on Athanor, over three QEMU runs of one firmware variable store (the stick and the target are virtio-blk disks at fixed PCI slots, since a
# boot entry holds its disk's slot):
#   A. the stick (a raw GPT image with an ESP holding the installer image) boots; over the cpu link `install` makes an ESP and the taisce partition in the
#      free space of the target disk, which holds another system's ESP with files and a partition of known bytes, writes the loader, kernel, bootfs and
#      command line, reads each back, and leaves a request for the boot entry on the stick. The host then checks the other system's files, partition
#      and table entries byte for byte, and the installed files against the build.
#   B. the stick boots again: its loader makes the entry, sets BootNext and resets (QEMU, -no-reboot, ends).
#   C. the target alone, no stick: the firmware starts the installed system from its entry, and its fs makes a volume in the new taisce partition.
# Written for this tree. Correctness only.
#   check-install.sh INSTALL-ESP-DIR BASE-ESP-DIR EDK2-DIR CORES VX LOADER-NAME
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
iesp="$1"; base="$2"; edk2="$3"; cores="$4"; vx="$5"; loader="$6"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export LC_ALL=C
fail() { echo "FAIL: $*"; exit 1; }
ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b
stick="$work/stick.img"; target="$work/target.img"
"$here/../../tools/install-stick.sh" "$vx" "$iesp" "$stick" 512M '*' >"$work/stick.log" 2>&1 || { tail -3 "$work/stick.log"; fail "the stick"; }
"$vx" disk "$target" 512M esp:64M:efi "other:128M:$ufs" >"$work/make.log" 2>&1 || fail "vx disk: $(tail -2 "$work/make.log")"
for d in EFI EFI/BOOT EFI/FreeBSD EFI/ubuntu croi; do "$vx" fat "$target@esp" mkdir "$d" || fail "mkdir $d"; done
"$vx" fat "$target@esp" put-pattern 1 150000 EFI/BOOT/BOOTAA64.EFI
"$vx" fat "$target@esp" put-pattern 2 70000 EFI/FreeBSD/loader.efi
printf 'shim' >"$work/shim"; "$vx" fat "$target@esp" put "$work/shim" EFI/ubuntu/shimaa64.efi
"$vx" fat "$target@esp" put-pattern 3 40000 croi/croi.20261031
"$vx" fat pattern "$work/other.bin" 9 134217728
dd if="$work/other.bin" of="$target" bs=1048576 seek=65 conv=notrunc status=none
entry_hex() { dd if="$1" bs=1 skip=$((1024 + ($2 - 1) * 128 + $3)) count="$4" status=none | od -An -tx1 | tr -d ' \n'; }
e1="$(entry_hex "$target" 1 0 128)"; e2="$(entry_hex "$target" 2 0 128)"
export ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_VARS="$work/vars.raw" ATHANOR_BOOT_ADDR=0x10 ATHANOR_DISK_ADDR=0x11 ATHANOR_BOOT_SECONDS=240

# A
ATHANOR_BOOT_IMAGE="$stick" ATHANOR_DISK="$target" ATHANOR_LINK_CMD='install --disk /dev/sdF1 --stick /dev/sdF0 --esp new --taisce rest --place last --yes' \
ATHANOR_LINK_EXPECT='install: passed' \
  "$here/check-boot-uefi.sh" "$iesp" "$edk2" "$cores" '^athanor: linkd: session ended$' || fail "A: the installer did not pass"
same() { "$vx" fat "$target@$1" cat "$2" | cmp -s - "$3" || fail "$4"; }
for spec in "1 150000 EFI/BOOT/BOOTAA64.EFI" "2 70000 EFI/FreeBSD/loader.efi" "3 40000 croi/croi.20261031"; do
  set -- $spec; "$vx" fat "$target@esp" cat "$3" >"$work/got"; "$vx" fat pattern "$work/want" "$1" "$2"
  cmp -s "$work/got" "$work/want" || fail "A: the other system's $3 differs"
done
"$vx" fat "$target@esp" cat EFI/ubuntu/shimaa64.efi | cmp -s - <(printf 'shim') || fail "A: the other system's shim differs"
dd if="$target" bs=1048576 skip=65 count=128 status=none | cmp -s - "$work/other.bin" || fail "A: the other system's partition differs"
[[ "$(entry_hex "$target" 1 0 128)" == "$e1" && "$(entry_hex "$target" 2 0 128)" == "$e2" ]] || fail "A: the other system's table entries changed"
for spec in "EFI/vectra/$loader $base/EFI/BOOT/$loader" "croi/kernel.elf $base/croi/kernel.elf" "croi/bootfs.img $base/croi/bootfs.img" "croi/cmdline $base/croi/cmdline"; do
  set -- $spec; same vectraos-esp "$1" "$2" "A: $1 on the new ESP is not the build's"
done
"$vx" fat "$stick@esp" cat croi/bootentry | grep -q '^next$' || fail "A: no request for the entry on the stick"
if command -v fsck_msdos >/dev/null; then
  "$vx" fat "$target@vectraos-esp" extract "$work/esp.img" && fsck_msdos -n "$work/esp.img" >/dev/null || fail "A: fsck_msdos finds the new ESP unclean"
fi

# B
ATHANOR_BOOT_IMAGE="$stick" ATHANOR_DISK="$target" ATHANOR_EXPECT_EXIT=1 ATHANOR_BOOT_SECONDS=90 \
  "$here/check-boot-uefi.sh" "$iesp" "$edk2" "$cores" '^boot entry: Boot[0-9A-F]+ added, last$' '^boot entry: resetting$' || fail "B: the entry was not made"

# C
ATHANOR_BOOT_IMAGE="$target" ATHANOR_BOOT_ADDR=0x11 ATHANOR_NO_DATA=1 ATHANOR_BOOT_SECONDS=90 \
  "$here/check-boot-uefi.sh" "$base" "$edk2" "$cores" '^fs: /dev/sdF0/taisce: made a volume$' || fail "C: the installed system did not start from its entry"
echo "ok: installed beside another system, the entry made, the installed system started from it"
