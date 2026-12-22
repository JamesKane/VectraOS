#!/usr/bin/env bash
# fatfs on a disk other systems share, over the cpu link: the host makes the disk (services/fatfs/tests/make-disk.sh: an ESP with the files other
# systems leave on one, and a Taisce partition), the guest has it as its third (sdF2) with fatfs serving the ESP at /mnt/esp, and over the link reads
# those files, makes a directory, copies a 150000-byte file and a small one into it, and renames one; then every disk's
# driver is killed, and both that volume and /data go on with the ones devmgr starts. Afterwards the host reads the ESP: the other
# systems' files are what they were, the new ones are there, byte for byte, and where the host has fsck_msdos it finds the volume clean.
#   check-fat.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
img="$work/disk.img"
"$here/../../services/fatfs/tests/make-disk.sh" "$vx" "$img" >"$work/make.log" 2>&1 || { echo "FAIL: make-disk: $(tail -3 "$work/make.log")"; exit 1; }
export ATHANOR_DISK2="$img" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture"
IFS= read -r -d '' ATHANOR_LINK_CMD <<'CMD'
ls /mnt/esp/EFI; cat /mnt/esp/EFI/ubuntu/shimaa64.efi; mkdir /mnt/esp/vectra; cp /mnt/term/root/hello.txt /mnt/esp/vectra/hello.txt; cp /mnt/esp/EFI/BOOT/BOOTAA64.EFI /mnt/esp/vectra/copy.efi; mv /mnt/esp/vectra/hello.txt '/mnt/esp/vectra/Moved Name.txt'; ls /mnt/esp/vectra; cat '/mnt/esp/vectra/Moved Name.txt'; echo kept >/data/kept; cd /devmgr/drivers; for(d in virtio-blk-*) echo kill $d >/devmgr/hosts/ctl; cat /data/kept '/mnt/esp/vectra/Moved Name.txt'; echo made-after-it >/mnt/esp/vectra/after.txt; echo made-after-it >/data/made; cat /data/made
CMD
export ATHANOR_LINK_CMD
export ATHANOR_LINK_EXPECT='shim'
export ATHANOR_LINK_ALSO='copy.efi' ATHANOR_LINK_ALSO2='made-after-it'
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: fatfs: /dev/sdF2/esp: read-write$' '2x:^devmgr: virtio-blk-[0-9a-f:.]+ exited [0-9]+, restarted$' '^athanor: linkd: session ended$' || exit 1
same() { # SEED SIZE PATH
  "$vx" fat "$img@esp" cat "$3" >"$work/got" 2>/dev/null
  "$vx" fat pattern "$work/want" "$1" "$2"
  cmp -s "$work/got" "$work/want" || { echo "FAIL: $3 differs"; exit 1; }
}
same 1 150000 EFI/BOOT/BOOTAA64.EFI
same 2 70000 EFI/FreeBSD/loader.efi
same 3 40000 croi/croi.20261031
same 4 20000 croi/BOOTAA64.EFI.20261031
same 1 150000 vectra/copy.efi
"$vx" fat "$img@esp" cat 'Long Named Other File.txt' | cmp -s - <(printf 'not ours') || { echo "FAIL: another system's long-named file differs"; exit 1; }
"$vx" fat "$img@esp" cat EFI/ubuntu/shimaa64.efi | cmp -s - <(printf 'shim') || { echo "FAIL: shim differs"; exit 1; }
"$vx" fat "$img@esp" cat 'vectra/Moved Name.txt' | cmp -s - "$here/../tests/link-fixture/hello.txt" || { echo "FAIL: the renamed file differs"; exit 1; }
"$vx" fat "$img@esp" cat vectra/after.txt | cmp -s - <(echo made-after-it) || { echo "FAIL: the file made after the restart differs"; exit 1; }
if command -v fsck_msdos >/dev/null; then
  "$vx" fat "$img@esp" extract "$work/esp.img" && fsck_msdos -n "$work/esp.img" >/dev/null || { echo "FAIL: fsck_msdos finds the volume unclean"; exit 1; }
fi
echo "ok: fatfs read, made and renamed files on a volume other systems share, and went on over its driver's restart"
