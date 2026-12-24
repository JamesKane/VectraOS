#!/usr/bin/env bash
# The sampler through the cpu link: `trace 1 DIR pages 1` (DIR the terminal's root: making a directory there is not served) records one second of the kernel's samples (trace(8)) and copies kernel.trace and procs to the
# terminal's files; then, on the host, `vx trace print` must read the recording (at least one sample, of the launcher: the start's own) and `vx trace
# profile` must name the launcher from the boot image. What the samples say about time is not judged. Written for this tree.
#   check-trace.sh ESP-DIR EDK2-DIR CORES VX ARCH BOOTFS-IMAGE
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; arch="$5"; bootfs="$6"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$work/root" ATHANOR_LINK_CMD="trace 1 /mnt/term/root pages 1" ATHANOR_LINK_EXPECT='trace: copied to /mnt/term/root' \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" || exit 1
prof="$work/root"
[ -s "$prof/kernel.trace" ] && [ -s "$prof/procs" ] || { echo "FAIL: no recording in $prof: $(ls -la "$prof" 2>&1)"; exit 1; }
grep -q '^process [0-9]* [0-9]* launcher$' "$prof/procs" || { echo "FAIL: procs doesn't name the launcher: $(cat "$prof/procs")"; exit 1; }
grep -q '^map ' "$prof/procs" || { echo "FAIL: procs has no mappings: $(cat "$prof/procs")"; exit 1; }
printed="$("$vx" trace print "$prof/kernel.trace" 2>&1)" || { echo "FAIL: vx trace print: $printed"; exit 1; }
n="$(printf '%s\n' "$printed" | sed -n 's/^# .*: process [0-9]*, \([0-9]*\) records.*/\1/p' | head -1)"
[ -n "$n" ] && [ "$n" -ge 1 ] || { echo "FAIL: no samples: $(printf '%s\n' "$printed" | head -5)"; exit 1; }
profile="$("$vx" trace profile "$prof" "$arch" --bootfs "$bootfs" 2>&1)" || { echo "FAIL: vx trace profile: $profile"; exit 1; }
printf '%s\n' "$profile" | grep -q launcher || { echo "FAIL: the profile doesn't name the launcher: $profile"; exit 1; }
echo "ok: $n samples in the recording; the profile names the launcher"
