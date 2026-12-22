#!/usr/bin/env bash
# The loader's boot entry (D187) on the Athanor profile, over two boots of one firmware variable store: a request file at \croi\bootentry makes an
# entry for the loader's own file (`added`), and the same request on a later boot finds it (`reused`). A fresh store has none: the control. Written
# for this tree. Correctness only.
#   check-entry.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$esp" "$work/esp"
printf 'place=first\n' >"$work/esp/croi/bootentry"
export ATHANOR_VARS="$work/vars.raw"
"$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^boot entry: Boot[0-9A-F]+ added, first$' '^cpu: ready on /dev/serial0$' || exit 1
"$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^boot entry: Boot[0-9A-F]+ reused, first$' '^cpu: ready on /dev/serial0$' || exit 1
rm -f "$ATHANOR_VARS"
if ATHANOR_BOOT_SECONDS=15 "$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^boot entry: Boot[0-9A-F]+ reused' >/dev/null 2>&1; then echo "FAIL: a fresh store reused an entry"; exit 1; fi
echo "ok: the boot entry was added, then reused"
