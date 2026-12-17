#!/usr/bin/env bash
# Boots an ESP holding the loader (its Athanor profile) and the Athanor kernel under QEMU virt (AArch64, tcg) with edk2, the way
# the board starts it (EL2, PSCI by smc, RAM above 4 GiB), and asserts the console has a line for every pattern. Written for this
# tree. Correctness only; nothing here is timed. The limit is a cap, not a measurement.
#   check-boot-uefi.sh [--bootfs FILE] ESP-DIR EDK2-DIR CORES PATTERN...   (grep -E patterns; all must appear)
# --bootfs FILE adds the lines the kernel must print for that file: its size, first word and the sum of its 8-byte words as it read
# through the handoff (the file is what the ESP's bootfs.img was made from, or any file the kernel should not match).
# Exits 0 when they all do. A control with a pattern that cannot appear must exit non-zero.
set -uo pipefail
bootfs=""; if [ "${1:-}" = "--bootfs" ]; then bootfs="$2"; shift 2; fi
esp="$1"; edk2="$2"; cores="$3"; shift 3
limit="${ATHANOR_BOOT_SECONDS:-120}"
work="$(mktemp -d)"; log="$work/console.log"; qpid=""
trap '[ -n "$qpid" ] && kill "$qpid" 2>/dev/null; rm -rf "$work"' EXIT
: >"$log"
cp "$edk2/aarch64/vars-template-pflash.raw" "$work/vars.raw"
qemu-system-aarch64 -machine virt,acpi=on,gic-version=3,virtualization=on -accel tcg -cpu max -smp "$cores" -m 6G \
  -display none -monitor none -serial "file:$log" -no-reboot \
  -drive "if=pflash,format=raw,readonly=on,file=$edk2/aarch64/QEMU_EFI-pflash.raw" -drive "if=pflash,format=raw,file=$work/vars.raw" \
  -drive "if=none,format=raw,file=fat:rw:$esp,id=esp" -device virtio-blk-pci,drive=esp >/dev/null 2>&1 &
qpid=$!
if [ -n "$bootfs" ]; then
  size=$(wc -c <"$bootfs" | tr -d ' ')
  head=$(od -An -tx4 -N4 "$bootfs" | tr -d ' ')
  sum=0; for w in $(od -An -v -tx8 "$bootfs"); do sum=$(( sum + 0x$w )); done   # 64-bit, wrapping, as the kernel adds
  sum=$(printf '%016x' "$sum")
  set -- "$@" "^athanor: bootfs $size bytes at 0x[0-9a-f]+ \(in the table\), head 0x0*$head, sum of its words 0x$sum\$"
fi
all_found() { local p; for p in "$@"; do tr -d '\r' <"$log" | grep -Eq -- "$p" || return 1; done; }
i=0
while [ "$i" -lt $((limit * 10)) ]; do
  all_found "$@" && { echo "ok: $*"; exit 0; }
  kill -0 "$qpid" 2>/dev/null || break
  sleep 0.1; i=$((i + 1))
done
echo "FAIL: not every pattern appeared in ${limit}s ($*); console tail:"; tr -d '\r' <"$log" | tail -12; exit 1
