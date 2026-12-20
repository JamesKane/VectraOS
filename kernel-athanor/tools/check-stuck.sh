#!/usr/bin/env bash
# The stuck report: a boot whose command line adds `athanor.watchdog=3` says, once, what every core and thread is doing while the system still runs
# (threads blocked on a signal, a call or an address, with their counters). The ESP is the base one with that word added. Written for this tree.
# Correctness only: the report's contents are checked for shape, not for what the threads wait on.
#   check-stuck.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$esp" "$work/esp"
printf '%s athanor.watchdog=3' "$(cat "$esp/croi/cmdline")" >"$work/esp/croi/cmdline"
"$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^athanor: stuck: the system has not ended; what runs:$' '^athanor: stuck: core 0 (idle|runs thread [0-9]+), [0-9]+ queued' \
  '^athanor: stuck: thread [0-9]+ of domain [0-9]+: blocked (on an address|on a signal|in a call|receiving|on a wait set)' '^athanor: stuck: thread [0-9]+ of domain [0-9]+: .*, pc 0x[0-9a-f]+$' || exit 1
echo "ok: the watchdog says what the threads wait on"
