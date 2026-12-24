#!/usr/bin/env bash
# Boots the Athanor kernel under QEMU virt (AArch64, tcg) and asserts its console says N cores
# came online. Not lifted: the workspace's tools/test-kernel.sh asserts the spikes' runs, which are
# not this branch's tests. Correctness only; nothing here is timed.
#   check-boot.sh ELF CORES EXPECTED   boots CORES cores, expects "athanor: EXPECTED cores online"
# Exits 0 when the line appears. Run with EXPECTED != CORES as the control: it must exit non-zero.
set -uo pipefail
elf="$1"; cores="$2"; want="$3"; limit="${ATHANOR_BOOT_SECONDS:-60}"
log="$(mktemp)"; trap 'kill "$qpid" 2>/dev/null; rm -f "$log"' EXIT
qemu-system-aarch64 -M virt,gic-version=3 -accel tcg -cpu max -smp "$cores" -m 4G \
  -display none -monitor none -serial "file:$log" -no-reboot -kernel "$elf" >/dev/null 2>&1 &
qpid=$!
# Wait for the line the kernel prints once every core is up, or for the QEMU process to end.
deadline=$((SECONDS + limit))                     # wall-clock seconds, not a count of sleeps
while [ "$SECONDS" -lt "$deadline" ]; do
  grep -q "^athanor: $want cores online" "$log" && { echo "ok: athanor: $want cores online"; exit 0; }
  kill -0 "$qpid" 2>/dev/null || break
  sleep 0.1
done
echo "FAIL: no 'athanor: $want cores online' in ${limit}s; console tail:"; tail -5 "$log"; exit 1
