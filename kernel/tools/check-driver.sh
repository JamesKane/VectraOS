#!/usr/bin/env bash
# The drivers and what serves them (user/test/swift/DeviceSuite.swift, RamdiskTest.swift, drivers/block/sdhci/tests/native,
# drivers/usb/tests/native): QEMU's devices, with an SD card, an eMMC and two USB sticks, one write-protected, that the host makes, each with one
# partition.
#   check-driver.sh ESP-DIR EDK2-DIR CORES VX PATTERN...
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; shift 4
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
for d in sd emmc stick; do "$vx" disk "$work/$d.img" 64M 'taisce:*' >"$work/make.log" 2>&1 || { echo "FAIL: vx disk: $(tail -3 "$work/make.log")"; exit 1; }; done
cp "$work/stick.img" "$work/locked.img"
export ATHANOR_SD="$work/sd.img" ATHANOR_EMMC="$work/emmc.img" ATHANOR_USB=1 ATHANOR_USB_STICK="$work/stick.img" ATHANOR_USB_LOCKED="$work/locked.img"
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "$@"
