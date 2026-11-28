#!/usr/bin/env bash
# make-disk.sh VX IMAGE: the disk boot-fat's QEMU gets (virtio-blk, slot
# 0x13): a GUID partition table with an EFI system partition, a FAT32
# volume vx made, that holds what other systems leave on one (the same
# files bin/fat-test checks), and a Taisce partition for the rest.
set -euo pipefail
vx=${1:?usage: make-disk.sh VX IMAGE}
img=${2:?usage: make-disk.sh VX IMAGE}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$(dirname "$img")"
rm -f "$img"
"$vx" disk "$img" 128M esp:64M:efi 'taisce:*'
for d in EFI EFI/BOOT EFI/FreeBSD EFI/ubuntu croi; do "$vx" fat "$img@esp" mkdir "$d"; done
"$vx" fat "$img@esp" put-pattern 1 150000 EFI/BOOT/BOOTAA64.EFI
"$vx" fat "$img@esp" put-pattern 2 70000 EFI/FreeBSD/loader.efi
printf 'shim' >"$tmp/shim"
"$vx" fat "$img@esp" put "$tmp/shim" EFI/ubuntu/shimaa64.efi
"$vx" fat "$img@esp" put-pattern 3 40000 croi/croi.20261031
"$vx" fat "$img@esp" put-pattern 4 20000 croi/BOOTAA64.EFI.20261031
printf 'not ours' >"$tmp/long"
"$vx" fat "$img@esp" put "$tmp/long" 'Long Named Other File.txt'
