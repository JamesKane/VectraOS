#!/usr/bin/env bash
# The stuck report: a boot whose command line adds `athanor.watchdog=N` says what every core and thread is doing while the system still runs, and what
# each blocked thread waits on. wedge(8), a service of the image, waits for nothing: a thread on a signal for bits no other waits for, one on an
# address no other uses, and the report must have both (it is made again every few seconds, so one comes after wedge has started, however long the
# boot takes). The same boot shows two things more of the command line: with `athanor.selftest=0` the debug kernel runs none of its self-tests and still
# boots the system, and `croi.log=` gives a default level and a component's (log-test(8), which the services levels and levels-warn run). The ESP
# is the base one with those words added. Written for this tree. Correctness only.
#   check-stuck.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$esp" "$work/esp"
printf '%s athanor.watchdog=3 athanor.watchdog.every=5 athanor.selftest=0 croi.log=debug,levels-warn=warning' "$(cat "$esp/croi/cmdline")" >"$work/esp/croi/cmdline"
export ATHANOR_KEEP_LOG="$work/log"
"$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^athanor: stuck: the system has not ended; what runs:$' '^athanor: stuck: core 0 (idle|runs thread [0-9]+), [0-9]+ queued' \
  '^athanor: stuck: thread [0-9]+ of domain ([0-9]+): blocked on a signal, number [0-9]+ of domain [0-9]+, for bits 0x0*5ed9e, pc 0x[0-9a-f]+$' \
  '^athanor: stuck: thread [0-9]+ of domain [0-9]+: blocked on an address 0x0*407ed9e000, pc 0x[0-9a-f]+$' \
  '^athanor: self-tests: off ' '^W> levels: passed at debug$' '^W> levels-warn: passed at warning$' || exit 1
if tr -d '\r' <"$work/log" | grep -E '^athanor: (EL0 ABI test|EL0 address space|threads): '; then echo "FAIL: a self-test ran"; exit 1; fi
echo "ok: the stuck report names what wedge's threads wait on; the self-tests were off; croi.log= gave the levels"
