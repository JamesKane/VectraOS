#!/usr/bin/env bash
# The lock screen's suite (services/radharc/tests/lock), on an encrypted volume: at boot Radharc asks for its passphrase, typed here at the keyboard; what
# the suite needs, its settings among it, is there only then. The suite ends fs itself later, and types the rest. Correctness only.
#   check-lock.sh ESP-DIR EDK2-DIR CORES PATTERN...
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export ATHANOR_DISK="$work/disk.img" ATHANOR_KEEP_LOG="$work/console.log"
echo "open sesame" | "${ATHANOR_VX:?}" disk "$ATHANOR_DISK" 64M 'taisce:*' --encrypt >"$work/make.log" 2>&1 || { cat "$work/make.log"; echo "FAIL: vx disk"; exit 1; }
export ATHANOR_TYPE='^radharc: the volume is locked: its passphrase is asked for on the screen$=>o p e n spc s e s a m e ret'
"$here/check-boot-uefi.sh" "$@" || exit 1
# What was typed is in no line of the log.
if grep -aqi "sesame" "$ATHANOR_KEEP_LOG"; then echo "FAIL: the passphrase is in the log"; exit 1; fi
