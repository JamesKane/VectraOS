#!/usr/bin/env bash
# Boots an ESP interactively (vx boot): the machine the tests boot (check-boot-uefi.sh), with a window for its screen, its console on this terminal
# (Ctrl-A x quits QEMU) and a network that reaches nothing but the ports forwarded from 127.0.0.1. Its disk and firmware variables are kept in WORK-DIR.
#   run.sh ARCH ESP-DIR EDK2-DIR WORK-DIR [HOST-PORT:GUEST-PORT]...
# ATHANOR_DISPLAY: QEMU's -display (`none` for no window).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export ATHANOR_ARCH="$1" ATHANOR_RUN="$4"
esp="$2"; edk2="$3"; shift 4
mkdir -p "$ATHANOR_RUN"
[ -e "$ATHANOR_RUN/data.img" ] || truncate -s 1G "$ATHANOR_RUN/data.img"
net="user,id=net0,restrict=on"
for f in "$@"; do net+=",hostfwd=tcp:127.0.0.1:${f%%:*}-:${f#*:}"; done
export ATHANOR_NETDEV="$net" ATHANOR_DISK="$ATHANOR_RUN/data.img" ATHANOR_VARS="$ATHANOR_RUN/vars.raw" ATHANOR_REBOOTS="-action reboot=reset"
exec "$here/check-boot-uefi.sh" "$esp" "$edk2" 4
