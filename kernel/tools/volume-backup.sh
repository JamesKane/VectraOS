#!/usr/bin/env bash
# Copies a partition of a board, read only, into the partition at 1 MiB of a disk image here (`vx disk IMAGE 65538M taisce:64G:taisce:GUID --blank`), so
# that vx fsck can check a copy of it (docs/boards/orangepi-6-plus/README.md, "What Athanor may write"). It fails if either end of the copy failed, if
# either end's dd counted another number of bytes than BYTES, or if the partition's SHA-256 before, the image's, and the partition's after are not one.
# Bash, with its `dd` a Mac's or FreeBSD's. Nothing is written on the board. BOARD-COMMAND runs its last argument there: "ssh -o HostKeyAlias=... root@...".
#   volume-backup.sh BOARD-COMMAND PARTITION BYTES IMAGE
set -o pipefail
B="$1"; P="$2"; N="$3"; I="$4"; S="$(dirname "$I")"
want=$($B "sha256 < $P" | awk '{print $1}') && [ ${#want} = 64 ] || { echo "FAIL: no hash of the partition"; exit 1; }
$B "dd if=$P bs=1m" 2>"$S/from" | dd of="$I" bs=1m seek=1 conv=notrunc 2>"$S/to"; st=("${PIPESTATUS[@]}")
[ "${st[*]}" = "0 0" ] || { echo "FAIL: the copy: board ${st[0]}, Mac ${st[1]}: $(tail -1 "$S/from")"; exit 1; }
for f in from to; do grep -q "^$N bytes" "$S/$f" || { echo "FAIL: $f: $(tail -1 "$S/$f"), not $N"; exit 1; }; done
got=$(dd if="$I" bs=1m skip=1 count=$((N >> 20)) 2>/dev/null | shasum -a 256 | awk '{print $1}')
again=$($B "sha256 < $P" | awk '{print $1}')
[ "$want" = "$got" ] && [ "$want" = "$again" ] || { echo "FAIL: hashes: before $want, the file $got, after $again"; exit 1; }
echo "ok: $N bytes, $got"
