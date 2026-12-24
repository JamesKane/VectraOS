#!/usr/bin/env bash
# The control of the boot check's `all:` patterns (check-boot-uefi.sh), beside check-controls.sh's, with a boot of its own. Correctness only.
#   check-cores.sh ESP-DIR EDK2-DIR CORES        (its environment as athanor-uefi-boot's)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
# athanor.cores=1: the same system booted with its threads kept to one core must say so (the line is there, with any numbers), and the check that
# every core ran threads (`all:`, every number the cores QEMU was given) must say no to that boot's log. This control boots once more, a small system
# with the boot test's two cpu link sessions (the system ends when the cpu server does).
one="$(mktemp -d)"; onelog="$one.console.log"
cp -R "$esp/." "$one/"
printf '%s athanor.cores=1\n' "$(tr -d '\n' <"$esp/croi/cmdline")" >"$one/croi/cmdline"
ran='^athanor: userboot: threads ran on [0-9]+ of [0-9]+ cores$'
if ! ATHANOR_KEEP_LOG="$onelog" ATHANOR_CALL_STATUSES= \
     "$here/check-boot-uefi.sh" "$one" "$edk2" "$cores" '^athanor: cmdline [0-9]+ bytes: ".* athanor.cores=1"$' "$ran" >"$one.out" 2>&1; then
  echo "FAIL: a boot with athanor.cores=1 did not say on how many cores its threads ran:"; cat "$one.out"; rm -rf "$one" "$one.out" "$onelog"; exit 1
fi
if ATHANOR_REPLAY="$onelog" ATHANOR_KEEP_LOG= ATHANOR_CALL_STATUSES= "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "all:$ran" >/dev/null 2>&1; then
  echo "FAIL: control cores passed: $(tr -d '\r' <"$onelog" | grep -E -- "$ran")"; rm -rf "$one" "$one.out" "$onelog"; exit 1
fi
rm -rf "$one" "$one.out" "$onelog"
echo "ok: a system kept to one core says so, and the check of every core says no to it"
