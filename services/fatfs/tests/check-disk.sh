#!/usr/bin/env bash
# check-disk.sh VX IMAGE: after boot-fat, the ESP the guest wrote to is what
# other systems would read: the files they left are byte for byte as
# make-disk.sh made them, VectraOS's are there, and where the host has
# fsck_msdos it finds the volume clean.
set -euo pipefail
vx=${1:?usage: check-disk.sh VX IMAGE}
img=${2:?usage: check-disk.sh VX IMAGE}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
same() { # SEED SIZE PATH
  "$vx" fat "$img@esp" cat "$3" >"$tmp/got"
  "$vx" fat pattern "$tmp/want" "$1" "$2"
  cmp "$tmp/got" "$tmp/want" || { echo "check-disk: $3 differs" >&2; exit 1; }
}
same 1 150000 EFI/BOOT/BOOTAA64.EFI
same 2 70000 EFI/FreeBSD/loader.efi
same 3 40000 croi/croi.20261031
same 4 20000 croi/BOOTAA64.EFI.20261031
same 5 200000 EFI/vectra/BOOTAA64.EFI
same 6 300000 croi/kernel.bin
same 7 1000000 croi/bootfs.img
"$vx" fat "$img@esp" cat 'Long Named Other File.txt' | cmp - <(printf 'not ours')
"$vx" fat "$img@esp" cat EFI/ubuntu/shimaa64.efi | cmp - <(printf 'shim')
"$vx" fat "$img@esp" ls croi | grep -q 'A Long Name With Spaces.txt'
# fsck_msdos wants the volume alone in a file.
if command -v fsck_msdos >/dev/null; then
  "$vx" fat "$img@esp" extract "$tmp/esp.img"
  fsck_msdos -n "$tmp/esp.img" >/dev/null
fi
echo "check-disk: ok"
