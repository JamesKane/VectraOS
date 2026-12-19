#!/usr/bin/env bash
# The clock over the cpu link: `date` in the guest says the host's UTC date, which is firmware's clock as the loader read it (QEMU gives the host's).
# The host's date is taken before the boot and after it, so a boot across midnight is judged against whichever the guest said. Correctness only.
#   check-time.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
export ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD='date'
before="$(date -u +%Y-%m-%d)"
ATHANOR_LINK_EXPECT="$before " "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: linkd: session ended$' && { echo "ok: the guest's date is the host's, $before"; exit 0; }
after="$(date -u +%Y-%m-%d)"
[ "$after" != "$before" ] || exit 1
ATHANOR_LINK_EXPECT="$after " "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: linkd: session ended$' || exit 1
echo "ok: the guest's date is the host's, $after"
