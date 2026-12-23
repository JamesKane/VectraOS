#!/usr/bin/env bash
# The kernel names no board's device by address: where a device is comes from the loader's handoff or from the program the device is granted to. Every
# page-aligned address of 16 MiB or more written in the kernel's sources must be in the list below, which has what isn't a board's device.
# Written for this tree.
#   check-addresses.sh KERNEL-DIR
set -uo pipefail
kernel="$1"
allowed="$(cat <<'LIST' | sed 's/ .*//' | sort -u
80000000 a mask, and QEMU -kernel's second GiB of RAM
c0000000 QEMU -kernel's third GiB of RAM
40000000 QEMU -kernel's RAM, and the distance from userboot's code to its stack
100000000 RAM_BASE
84000000 PSCI's function numbers
f0000000 a mask of the flags
ffff0000 a mask
9000000 QEMU virt's console, without a loader
8000000 QEMU virt's GIC distributor, without a loader
80a0000 QEMU virt's redistributors, without a loader
fec00000 amd64: the first I/O APIC, which the architecture places
fee00000 amd64: the local APIC, which the architecture places
2000001000 the address-space test's own addresses
2000005000 the address-space test's own addresses
2000100000 the ABI test's data
7ffffff000 the end of user memory
7fffffe000 the support page
LIST
)"
found="$(find "$kernel" \( -path "$kernel/tests" -o -path "$kernel/crucible/host" \) -prune -o \( -name '*.swift' -o -name '*.S' -o -name '*.h' \) -print0 |
  xargs -0 sed -E 's,//.*,,' | grep -oE '0x[0-9A-Fa-f_]+' | tr -d _ | tr 'A-F' 'a-f' | sed -E 's/^0x0*//' | grep -E '^[0-9a-f]{4,7}000$' | sort -u)"
[ -n "$found" ] || { echo "FAIL: no address found at all in $kernel: the check looks at nothing"; exit 1; }
new="$(comm -23 <(echo "$found") <(echo "$allowed"))"
[ -z "$new" ] || { echo "FAIL: addresses in the kernel's sources that are not in this script's list:"
  for a in $new; do echo "  0x$a"; done; echo "a device's address comes from the handoff; what is no device's goes in the list, with what it is"; exit 1; }
echo "ok: the kernel's sources name no device's address but QEMU's defaults and amd64's APICs"
