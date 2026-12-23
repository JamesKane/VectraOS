#!/usr/bin/env bash
# The files of fs(4)'s volume mapped by a client (user/test/swift/FsSuite.swift), in two boots of one disk: made and read while fs has their pages, then
# read cold, each page brought in by the client's fault; cut and removed while they are mapped; and let go for others. Correctness only.
#   check-files.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export ATHANOR_DISK="$work/disk.img"
truncate -s 64M "$ATHANOR_DISK"
export ATHANOR_MEMORY=4G  # fs keeps files in an eighth of it, which the suite fills
end='^athanor: userboot: its domain ended \(reaped\), exit code 0, 0 threads left, 0 frames leaked$'
"$here/check-boot-uefi.sh" "$@" '^fs: /dev/sdF1/data: made a volume$' '^swift: files warm passed$' '^athanor: launcher: fstest ended with 0$' "$end" || exit 1
"$here/check-boot-uefi.sh" "$@" '^fs: /dev/sdF1/data: mounted the volume$' '^swift: files cold passed$' '^athanor: launcher: fstest ended with 0$' "$end" || exit 1
echo "ok: files mapped warm and cold, cut and removed under their mappings, and let go"
