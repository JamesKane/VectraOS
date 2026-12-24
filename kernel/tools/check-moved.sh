#!/usr/bin/env bash
# A machine with 2 GiB of RAM has none at 4 GiB, where the kernel is linked: the loader must put it below and relocate it, and the system come up. Then
# what depends on its place: a warm boot, which relocates the new kernel for the same one (check-warm.sh), and the panic record, which the next boot looks
# for there (check-panic-record.sh). Correctness only.
#   check-moved.sh ESP-DIR EDK2-DIR CORES VX KERNEL-ELF BOOTFS-IMAGE       (its environment as the warm boot test's)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export ATHANOR_MEMORY=2G
moved() {  # LOG WHAT: every kernel of the log was below 4 GiB, and there was one
  tr -d '\r' <"$1" >"$work/log"
  grep -qE '^kernel: layout at 0x[0-9a-f]{1,8}, ' "$work/log" && ! grep -qE '^kernel: layout at 0x[0-9a-f]{9,}, ' "$work/log" && return 0
  echo "FAIL: $2: the kernel was not put below 4 GiB: $(grep '^kernel: layout' "$work/log")"; exit 1
}
ATHANOR_KEEP_LOG="$work/warm" "$here/check-warm.sh" "$1" "$2" "$3" "$4" "$5" "$6" own || exit 1
moved "$work/warm" "warm boot"
ATHANOR_KEEP_LOG="$work/panic" "$here/check-panic-record.sh" "$1" "$2" "$3" || exit 1
moved "$work/panic" "panic record"
echo "ok: a kernel put below 4 GiB came up, booted a kernel warm in its place and left its panic for the next boot"
