#!/usr/bin/env bash
# A long file of the terminal's tree comes across the cpu link over a ring (D103): a file of about 1.6 MiB is made for /mnt/term, and the guest sums it
# where it is (`cksum`, which reads it whole: a first read by messages, then a ring that linkd serves as 9P reads in flight together) and copies it to
# /data and sums the copy (a ring on taisced's file too). Both sums must be the host's `cksum` of the original, and linkd must say that reads were in
# flight together and that rings answered entries. Nothing here is timed.
#   check-import.sh ESP-DIR EDK2-DIR CORES VX ARCH
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; arch="$5"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
seq 1 250000 >"$work/root/big.txt"
read -r crc size _ < <(cksum "$work/root/big.txt")
export ATHANOR_ARCH="$arch" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$work/root" ATHANOR_BOOT_SECONDS="${ATHANOR_BOOT_SECONDS:-120}"
export ATHANOR_LINK_CMD='cksum /mnt/term/root/big.txt; cp /mnt/term/root/big.txt /data/big.txt; cksum /data/big.txt; echo import-done'
export ATHANOR_LINK_EXPECT="$crc $size /mnt/term/root/big.txt" ATHANOR_LINK_ALSO="$crc $size /data/big.txt"
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: linkd: peak ([2-9]|[1-9][0-9]+) reads in flight$' \
  '^athanor: linkd: rings answered [1-9][0-9]* entries, at most [0-9]+ ready at once$' '^athanor: linkd: session ended$'
