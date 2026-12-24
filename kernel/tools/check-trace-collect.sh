#!/usr/bin/env bash
# A trace session's recording over the console: trace-test records zones, counters, marks and a flow in two programs, checks them, and prints both
# files as td-trace lines; then, on the host, `vx trace collect` must put them together from the console (a missing piece is an error) and `vx trace
# summary` must find the zones by name. Nothing here is timed.
#   check-trace-collect.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
ATHANOR_KEEP_LOG="$work/console.log" "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^trace-test: ([0-9]+) of \1 checks passed$' \
  '^athanor: launcher: trace-test ended with 0$' '^athanor: userboot: its domain ended \(reaped\), exit code 0, 0 threads left, 0 frames leaked$' || exit 1
"$vx" trace collect "$work/console.log" "$work/trace" || exit 1
for f in 1-trace-test 2-child; do [ -s "$work/trace/$f.trace" ] || { echo "FAIL: no $f: $(ls "$work/trace")"; exit 1; }; done
summary="$("$vx" trace summary "$work/trace" 2>&1)" || { echo "FAIL: vx trace summary: $summary"; exit 1; }
printf '%s\n' "$summary" | grep -Eq '^\| *`?work`? *\| *10 *\|' || { echo "FAIL: the summary lacks the 10 zones 'work': $summary"; exit 1; }
echo "ok: two programs' recording came over the console whole"
