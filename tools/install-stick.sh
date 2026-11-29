#!/usr/bin/env bash
# install-stick.sh VX ESP-DIR IMAGE DISK-SIZE ESP-SIZE [ANSWERS]
#
# An installer stick's disk image (install(8)): a GUID partition table
# holding one EFI system partition of ESP-SIZE (a size, or `*` for the rest
# of DISK-SIZE bytes), a FAT32 volume vx made, with every file of ESP-DIR on
# it (build/<arch>/esp-board-install: \EFI\BOOT\BOOTAA64.EFI, which the
# firmware boots by its removable path, and \croi). ANSWERS, if given, is a
# file that becomes \croi\install, the words the installer needs no question
# for. The image is a sparse file; a stick of the same size is written from it
# (the first megabytes and the last one: the table's backup is at the end).
set -euo pipefail
vx=${1:?usage: install-stick.sh VX ESP-DIR IMAGE DISK-SIZE ESP-SIZE [ANSWERS]}
esp=${2:?usage: install-stick.sh VX ESP-DIR IMAGE DISK-SIZE ESP-SIZE [ANSWERS]}
img=${3:?usage: install-stick.sh VX ESP-DIR IMAGE DISK-SIZE ESP-SIZE [ANSWERS]}
size=${4:?usage: install-stick.sh VX ESP-DIR IMAGE DISK-SIZE ESP-SIZE [ANSWERS]}
espsize=${5:?usage: install-stick.sh VX ESP-DIR IMAGE DISK-SIZE ESP-SIZE [ANSWERS]}
answers=${6:-}

rm -f "$img"
"$vx" disk "$img" "$size" "esp:$espsize:efi"
(cd "$esp" && find . -mindepth 1 -type d | sort) | while read -r d; do
  "$vx" fat "$img@esp" mkdir "${d#./}"
done
(cd "$esp" && find . -type f | sort) | while read -r f; do
  "$vx" fat "$img@esp" put "$esp/${f#./}" "${f#./}"
done
if [[ -n $answers ]]; then
  "$vx" fat "$img@esp" mkdir croi 2>/dev/null || true
  "$vx" fat "$img@esp" put "$answers" croi/install
fi
