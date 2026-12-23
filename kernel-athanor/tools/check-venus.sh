#!/usr/bin/env bash
# Boots the venus variant with QEMU's GL virtio GPU: loinnir-test draws through Venus on this machine's GPU and judges the pixels read back.
# Linux only: QEMU needs virtio-gpu-gl-pci with Venus, egl-headless and memfd memory (6 GiB). VK_DRIVER_FILES names the Vulkan driver QEMU
# renders on (any of the machine's without it).
#   check-venus.sh BUILD-DIR EDK2-DIR ARCH
# Its first line says which GPU and driver the test ran on. Exits 0 only if loinnir-test passed, 1 if not, 2 where this QEMU can't run it.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
build="$1"; edk2="$2"; arch="$3"
qemu=qemu-system-aarch64; [ "$arch" != amd64 ] || qemu=qemu-system-x86_64
devices="$("$qemu" -device help 2>/dev/null)"
case "$devices" in *'"virtio-gpu-gl-pci"'*) ;; *) echo "check-venus: no GPU: this $qemu has no virtio-gpu-gl-pci"; exit 2 ;; esac
export ATHANOR_ARCH="$arch" ATHANOR_GPU=venus ATHANOR_BOOT_SECONDS="${ATHANOR_BOOT_SECONDS:-300}" ATHANOR_KEEP_LOG="${ATHANOR_KEEP_LOG:-$build/venus.console.log}"
export ATHANOR_QEMU_ERR="${ATHANOR_QEMU_ERR:-$build/venus.qemu.log}"
rm -f "$ATHANOR_KEEP_LOG" "$ATHANOR_QEMU_ERR"
out="$("$here/check-boot-uefi.sh" "$build/esp-athanor-venus" "$edk2" 4 '^virtio-gpu: .*3D: capsets .*host-visible ' '^loinnir-test: on ' \
  '^loinnir-test: passed \([1-9][0-9]* checks\)$' '^athanor: launcher: loinnir-test ended with 0$')"
status=$?
on="$(tr -d '\r' 2>/dev/null <"$ATHANOR_KEEP_LOG" | sed -n 's/^loinnir-test: on //p' | head -1)"
if [ "$status" = 0 ]; then verdict="the pixels read back are right"; else verdict="FAILED"; fi
echo "check-venus: $arch on ${on:-no GPU} by ${VK_DRIVER_FILES:-any Vulkan driver of this machine}: $verdict"
printf '%s\n' "$out"
[ "$status" = 0 ] || { echo "check-venus: QEMU said:"; tail -5 "$ATHANOR_QEMU_ERR" 2>/dev/null; }
tr -d '\r' 2>/dev/null <"$ATHANOR_KEEP_LOG" | grep -a '^loinnir-test: \|^virtio-gpu: ' | tail -40
exit "$status"
