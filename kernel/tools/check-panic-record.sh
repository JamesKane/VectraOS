#!/usr/bin/env bash
# The panic record: a boot whose command line says `athanor.panic=masked athanor.panic.reset=1` panics while another core holds the console's lock, its
# interrupts masked, and never lets go; it writes its record and resets the machine all the same. QEMU is left to reboot (-action reboot=reset), and the
# next boot must say `THE PREVIOUS BOOT PANICKED`, print the panic's own line from the record, and come up to the end of its start (two frame tables
# and two lines of where the kernel is, in one log). The second boot does not panic again: a record found means the test has been run. (A panic with nothing held: check-panic.sh.)
# Written for this tree. Correctness only.
#   check-panic-record.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$esp" "$work/esp"
printf 'athanor.test=handoff athanor.panic=masked athanor.panic.reset=1' >"$work/esp/croi/cmdline"
ATHANOR_REBOOTS='-action reboot=reset' ATHANOR_BOOT_SECONDS=90 "$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" \
  '^athanor: PANIC: (exception, vector|unexpected trap, vector)' '^athanor: THE PREVIOUS BOOT PANICKED: core [0-9]+ at [0-9]+ ms, last [0-9]+ bytes of its log:$' \
  '^athanor: previous: .*athanor: PANIC: (exception, vector|unexpected trap, vector)' '2x:^athanor: frame table: ' '2x:^athanor: kernel at ' || exit 1
echo "ok: a panic beside a core that held a lock left its record, the machine reset, and the next boot read it"
