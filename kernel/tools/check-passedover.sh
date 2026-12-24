#!/usr/bin/env bash
# What a restart does where a device may still be writing memory: a driver that never stops its device, in two images (user/test/swift/PlatformTest.swift).
# Where the machine's reset stops the device, a reboot goes on. Where it needn't (the record says `own-mmu`, as a GPU's), a warm boot and a reboot are
# refused, however often one is asked for, and the end of the launch doesn't reset the machine either.
#   check-passedover.sh ESP-DIR ESP-DIR-OWN EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; own="$2"; edk2="$3"; cores="$4"
rng="devmgr: mmio-rng-acpi-_SB_.VR00"
late="^W> $rng didn't stop its device in time: passed over$"
unquiet="hasn't quieted the devices:"; writing="$rng: its driver didn't answer in time, so its device may still be writing:"
log="$(mktemp)" || exit 1; trap 'rm -f "$log"' EXIT
export ATHANOR_KEEP_LOG="$log"
never() { ! tr -d '\r' <"$log" | LC_ALL=C grep -aqE -- "$1" || { tail -30 "$log"; echo "FAIL: $2"; exit 1; }; }
ATHANOR_EXPECT_EXIT=1 "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "$late" \
  "^W> $writing no other kernel can start in this one's place$" \
  "^athanor: launcher: reboot: devmgr didn't take its shutdown line$" "^athanor: launcher: rebooting$" || { echo "FAIL: a reboot over a device that a reset stops"; exit 1; }
never "the launch has ended|resetting the machine" "the launch's end went ahead of the reboot"
[ "$(tr -d '\r' <"$log" | LC_ALL=C grep -ac "devmgr didn't take its shutdown line")" = 1 ] || { echo "FAIL: devmgr's refusal isn't said once"; exit 1; }
"$here/check-boot-uefi.sh" "$own" "$edk2" "$cores" "$late" \
  "^W> $writing a reset needn't stop it: turn the power off before another system starts$" \
  "2x:^athanor: launcher: warmboot: devmgr $unquiet they may still write memory; turn the power off$" \
  "^athanor: launcher: reboot failed: devmgr $unquiet a GPU may run on in the next system's memory; turn the power off$" \
  "^athanor: launcher: the launch has ended, and the machine stays up: turn the power off$" || { echo "FAIL: a restart over a device that a reset needn't stop"; exit 1; }
never "resetting the machine|launcher: rebooting" "the machine was reset over a device that a reset needn't stop"
echo "ok: a restart waits for no device that a reset stops, and is refused over one that it needn't"
