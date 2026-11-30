#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# The report's boots (vk-cts(8), D205): one boot of QEMU with Venus (or a build's own QEMU arguments) for each shard
# of the cases (cases.sh), each on an image made from esp-vkcts-test with that shard's list as its lib/vk-cts/shard,
# each ended after LIMIT seconds (270: no boot may take over 5 minutes), its console kept in LOGDIR/shardNN.log.
# ports/vk-cts/report.sh turns the logs into the report. Not a test: nothing here judges a result.
#
#   ports/vk-cts/shards.sh ARCH [-d LOGDIR] [-l LIMIT] [-p PARALLEL] [SHARD...]
#     ARCH       the build tree's arch (build/ARCH, with esp-vkcts-test and bootfs-vkcts-test built)
#     LOGDIR     where the logs go (build/vk-cts-logs/ARCH)
#     SHARD      the shards' numbers to run (all of them)
#     PARALLEL   boots at once (1: they share the host's GPU)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
arch=${1:?usage: shards.sh ARCH [-d LOGDIR] [-l LIMIT] [-p PARALLEL] [SHARD...]}
shift
logdir="$ROOT/build/vk-cts-logs/$arch"
limit=270
parallel=1
while [[ ${1-} == -* ]]; do
    case $1 in
        -d) logdir=$2; shift 2 ;;
        -l) limit=$2; shift 2 ;;
        -p) parallel=$2; shift 2 ;;
        *) echo "shards.sh: unknown option $1" >&2; exit 2 ;;
    esac
done
B="$ROOT/build/$arch"
VX="${VX:-$ROOT/.build/debug/vx}"
[[ -f "$B/vkcts-entries" && -f "$B/vkcts-qemu" ]] || { echo "shards.sh: $B has no vkcts image: build esp-vkcts-test there" >&2; exit 1; }
[[ -x "$VX" ]] || { echo "shards.sh: no $VX: swift build --product vx" >&2; exit 1; }

# The boot's QEMU: qemu.sh, the firmware's directory, then the arguments.
qemu=() ; i=0
while IFS= read -r line; do
    case $i in 0) qemu_sh=$line ;; 1) edk2=$line ;; *) qemu+=("$line") ;; esac
    i=$((i + 1))
done <"$B/vkcts-qemu"
entries=()
while IFS= read -r line; do [[ -n $line ]] && entries+=("$line"); done <"$B/vkcts-entries"

# The driver on the host for Venus, as boot-venus has it.
if [[ -z ${VK_DRIVER_FILES-} ]]; then
    d=$(sed -n 's/^CROI_VENUS_VK_DRIVER_FILES:[A-Z]*=//p' "$B/CMakeCache.txt")
    [[ -n $d ]] && export VK_DRIVER_FILES=$d
fi

cases="$B/vk-cts-cases"
if (($# > 0)); then
    shards=("$@")
else
    shards=()
    for ((s = 0; s < $(cat "$cases/shards"); s++)); do shards+=("$s"); done
fi
mkdir -p "$logdir"

one() {
    local n; n=$(printf '%02d' "$1")
    local work="$logdir/work$n" log="$logdir/shard$n.log"
    rm -rf "$work"
    mkdir -p "$work"
    "$VX" mkbootfs "$work/bootfs.img" "${entries[@]}" "lib/vk-cts/shard=$cases/shard$n.txt" >"$work/mkbootfs.log" 2>&1
    cp -R "$B/esp-vkcts-test" "$work/esp"
    cp "$work/bootfs.img" "$work/esp/croi/bootfs.img"
    local start=$SECONDS
    # --test waits for the launcher's end; --exits lets the guest power off by itself.
    "$qemu_sh" --test "userboot: bin/launcher exited with" --exits --timeout "$limit" "$arch" "$work/esp" "$work/qemu" \
        "$edk2" "${qemu[@]}" >"$log" 2>&1 || echo "shards.sh: shard $n: qemu.sh failed" >&2
    echo "vectraos: vk-cts: shard $n: $((SECONDS - start)) s, $(grep -c "^Test case '" "$log" || true) cases begun, log $log"
    rm -rf "$work"
}

running=0
for s in "${shards[@]}"; do
    one "$s" &
    running=$((running + 1))
    if ((running >= parallel)); then wait -n || true; running=$((running - 1)); fi
done
wait
