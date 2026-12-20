#!/usr/bin/env bash
# A long file of the terminal's tree comes across the cpu link over a ring (D103), and goes back over one: a file of about 1.6 MiB is made for
# /mnt/term, and the guest sums it where it is (`cksum`, which reads it whole: a first read by messages, then a ring that linkd serves as 9P reads
# in flight together), copies it to /data and sums the copy (a ring on taisced's file too, for the reads and the writes), then copies that back
# to /mnt/term (its writes behind on a ring that linkd serves as 9P writes in order) and sums what arrived. Every sum must be the host's `cksum`
# of the original, the file that came back must be the original byte for byte on the host, and linkd must say that reads were in flight
# together and that its rings answered writes. Nothing here is timed.
#   check-import.sh ESP-DIR EDK2-DIR CORES VX ARCH
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; arch="$5"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
seq 1 250000 >"$work/root/big.txt"
read -r crc size _ < <(cksum "$work/root/big.txt")
export ATHANOR_ARCH="$arch" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$work/root" ATHANOR_BOOT_SECONDS="${ATHANOR_BOOT_SECONDS:-120}"
export ATHANOR_LINK_CMD='cksum /mnt/term/root/big.txt; cp /mnt/term/root/big.txt /data/big.txt; cksum /data/big.txt; cp /data/big.txt /mnt/term/root/back.txt; cksum /mnt/term/root/back.txt; echo import-done'
export ATHANOR_LINK_EXPECT="$crc $size /mnt/term/root/back.txt" ATHANOR_LINK_ALSO="$crc $size /data/big.txt" ATHANOR_LINK_ALSO2="$crc $size /mnt/term/root/big.txt"
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: linkd: peak ([2-9]|[1-9][0-9]+) reads in flight$' \
  '^athanor: linkd: rings answered [1-9][0-9]* entries, [1-9][0-9]* of them writes, at most [0-9]+ ready at once$' '^athanor: linkd: session ended$' || exit 1
cmp "$work/root/big.txt" "$work/root/back.txt" || { echo "FAIL: the file copied back to the terminal is not the original"; exit 1; }
