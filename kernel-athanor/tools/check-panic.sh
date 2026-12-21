#!/usr/bin/env bash
# The kernel's panic: a boot whose command line says `athanor.panic=fatal` ends in a message and the machine off, one that says `athanor.panic=fault` in a
# message and a halt, whatever the arch's trap was (a store to an unmapped page of the kernel's). On arm64 `athanor.panic=stack` faults with sp
# pointing nowhere, so the report itself faults: one line says both. The ESP is the base one with that command line.
# Written for this tree. Correctness only.
#   check-panic.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
modes="fatal fault"; [ -e "$esp/EFI/BOOT/BOOTAA64.EFI" ] && modes="$modes stack"
for mode in $modes; do
  rm -rf "$work/esp"; cp -R "$esp" "$work/esp"
  printf 'athanor.test=handoff athanor.panic=%s' "$mode" >"$work/esp/croi/cmdline"
  case $mode in
    fatal) want='^athanor: PANIC: panic test: fatal$' ;;
    stack) want='^athanor: PANIC: exception in a panic, first esr 0x[0-9a-f]+ elr 0x[0-9a-f]+ far 0x0*700000000000, then vector 4 ' ;;
    *) want='^athanor: PANIC: (exception, vector|unexpected trap, vector)' ;;
  esac
  ATHANOR_BOOT_SECONDS=40 "$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" "$want" || { echo "FAIL: $mode"; exit 1; }
done
echo "ok: a panic says so, and stops the machine"
