#!/usr/bin/env bash
# The controls of the boot check (a check must be able to fail): each judges a console log a boot kept, as check-boot-uefi.sh does a live one, against a
# pattern that cannot appear (a count off by one, a command line nobody gave, a file that is not the bootfs, a platform the boot did not take) and must
# say no. One boot serves all of them but the last: its log is the one the boot test just passed (the cores control boots once more, below). First a pattern that does appear must say yes, so that a replay
# that fails every time cannot make the controls pass. Written for this tree. Correctness only; nothing here is timed.
#   check-controls.sh LOG KERNEL-ELF ESP-DIR EDK2-DIR CORES        (ATHANOR_ARCH as for check-boot-uefi.sh)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
log="$1"; elf="$2"; esp="$3"; edk2="$4"; cores="$5"
replay() { ATHANOR_REPLAY="$log" ATHANOR_CONTROLS= ATHANOR_KEEP_LOG= ATHANOR_LINK_EXPECT= ATHANOR_LINK_INPUT= ATHANOR_EXPECT_EXIT= ATHANOR_CALL_STATUSES= "$here/check-boot-uefi.sh" "$@" >/dev/null 2>&1; }
replay "$esp" "$edk2" "$cores" '^athanor: [0-9]+ cores online$' || { echo "FAIL: the replay of a boot's log does not find a line that is there"; exit 1; }
control() { local name="$1"; shift; if replay "$@"; then echo "FAIL: control $name passed"; exit 1; fi; }
if [ "${ATHANOR_ARCH:-arm64}" = "amd64" ]; then
  control handoff "$esp" "$edk2" "$cores" '^athanor: no loader handoff$'
else
  control platform "$esp" "$edk2" "$cores" '^athanor: platform from QEMU virt defaults'
  control cmdline "$esp" "$edk2" "$cores" '^athanor: cmdline [0-9]+ bytes: "athanor.test=something-else"$'
fi
control abi "$esp" "$edk2" "$cores" '^athanor: EL0 ABI test: 16 of 17 checks passed$'
control vm "$esp" "$edk2" "$cores" '^athanor: EL0 address space: 6 of 7 checks passed$'
control threads "$esp" "$edk2" "$cores" '^athanor: threads: 7 of 8 checks passed'
control smp "$esp" "$edk2" "$cores" '^athanor: threads on 4 cores: 11 of 12 checks passed'
control userboot "$esp" "$edk2" "$cores" '^athanor: userboot: its domain ended \(reaped\), exit code 1,'
control frames "$esp" "$edk2" "$cores" '^athanor: frame table: .*EXERCISE FAILED$'
control bootfs --bootfs "$elf" "$esp" "$edk2" "$cores"
# A probe that said it skipped for want of its device: on QEMU every device is there, so the boot check must say no to the log with that line.
skipped="$(mktemp)"; tr -d '\r' <"$log" >"$skipped"; echo "athanor: hwprobe: skipped, no edu" >>"$skipped"
if ATHANOR_REPLAY="$skipped" ATHANOR_CONTROLS= ATHANOR_KEEP_LOG= ATHANOR_LINK_EXPECT= ATHANOR_LINK_INPUT= ATHANOR_EXPECT_EXIT= ATHANOR_CALL_STATUSES= ATHANOR_NO_VIRTIO= \
   "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: [0-9]+ cores online$' >/dev/null 2>&1; then rm -f "$skipped"; echo "FAIL: control skipped passed"; exit 1; fi
rm -f "$skipped"
# The call-status table with every status taken out: the boot's calls returned some, so the check must say no.
if [ -n "${ATHANOR_CALL_STATUSES:-}" ]; then
  empty="$(mktemp)"; sed 's/: .*/:/' "$ATHANOR_CALL_STATUSES" >"$empty"
  if "$here/check-call-statuses.sh" "$log" "$empty" "$here/../kernel/include/athanor/abi.h" >/dev/null 2>&1; then rm -f "$empty"; echo "FAIL: control call-statuses passed"; exit 1; fi
  rm -f "$empty"
fi
# athanor.cores=1: the same system booted with its threads kept to one core must say so (the line is there, with any numbers), and the check that
# every core ran threads (`all:`, every number the cores QEMU was given) must say no to that boot's log. This control boots once more, with the boot
# test's cpu link sessions (the system ends when the cpu server does).
one="$(mktemp -d)"; onelog="$one.console.log"
cp -R "$esp/." "$one/"
printf '%s athanor.cores=1\n' "$(tr -d '\n' <"$esp/croi/cmdline")" >"$one/croi/cmdline"
ran='^athanor: userboot: threads ran on [0-9]+ of [0-9]+ cores$'
if ! ATHANOR_KEEP_LOG="$onelog" ATHANOR_CONTROLS= ATHANOR_CALL_STATUSES= \
     "$here/check-boot-uefi.sh" "$one" "$edk2" "$cores" '^athanor: cmdline [0-9]+ bytes: ".* athanor.cores=1"$' "$ran" >"$one.out" 2>&1; then
  echo "FAIL: a boot with athanor.cores=1 did not say on how many cores its threads ran:"; cat "$one.out"; rm -rf "$one" "$one.out" "$onelog"; exit 1
fi
if ATHANOR_REPLAY="$onelog" ATHANOR_CONTROLS= ATHANOR_KEEP_LOG= ATHANOR_CALL_STATUSES= "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "all:$ran" >/dev/null 2>&1; then
  echo "FAIL: control cores passed: $(tr -d '\r' <"$onelog" | grep -E -- "$ran")"; rm -rf "$one" "$one.out" "$onelog"; exit 1
fi
rm -rf "$one" "$one.out" "$onelog"
echo "ok: every control said no to a log it should not match"
