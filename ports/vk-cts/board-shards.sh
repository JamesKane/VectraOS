#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# The report's boots on the Orange Pi 6 Plus (vk-cts(8), D205): one boot of the board for each shard of the cases
# (cases.sh), each from esp-board-vkcts with that shard's list as its lib/vk-cts/shard, through the board-run skill's
# script (its lock, the serial console, BootNext and the way back to the board's own system). A boot ends when the
# runner says its shard is done. Its console is kept in LOGDIR/shardNN.log; ports/vk-cts/report.sh turns the logs into
# the report. Not a test: nothing here judges a result. The board is the owner's: ask before running this.
#
#   ports/vk-cts/board-shards.sh [-d LOGDIR] [-n SIZE] [SHARD...]
#     LOGDIR     where the logs go (build/vk-cts-logs/board)
#     SIZE       the cases a shard (120: the board runs the slow cases natively; the images' 50 are for TCG)
#     SHARD      the shards' numbers to run (all of them)
#   BOARD, BOARD_TAG and the rest are board-run.sh's.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
logdir="$ROOT/build/vk-cts-logs/board"
size=120
while [[ ${1-} == -* ]]; do
    case $1 in
        -d) logdir=$2; shift 2 ;;
        -n) size=$2; shift 2 ;;
        *) echo "board-shards.sh: unknown option $1" >&2; exit 2 ;;
    esac
done
B="$ROOT/build/arm64"
VX="${VX:-$ROOT/.build/debug/vx}"
RUN="$ROOT/.claude/skills/board-run/board-run.sh"
[[ -f "$B/vkcts-board-entries" && -d "$B/esp-board-vkcts" ]] ||
    { echo "board-shards.sh: build esp-board-vkcts in $B first" >&2; exit 1; }
[[ -x "$VX" ]] || { echo "board-shards.sh: no $VX: swift build --product vx" >&2; exit 1; }

entries=()
while IFS= read -r line; do [[ -n $line ]] && entries+=("$line"); done <"$B/vkcts-board-entries"
mkdir -p "$logdir"
cases="$logdir/cases"
bash "$HERE/cases.sh" "$cases" 5 "$size" >/dev/null
if (($# > 0)); then
    shards=("$@")
else
    shards=()
    for ((s = 0; s < $(cat "$cases/shards"); s++)); do shards+=("$s"); done
fi
mkdir -p "$logdir"

for s in "${shards[@]}"; do
    n=$(printf '%02d' "$s")
    work="$logdir/work$n"
    rm -rf "$work"
    cp -R "$B/esp-board-vkcts" "$work"
    "$VX" mkbootfs "$work/croi/bootfs.img" "${entries[@]}" "lib/vk-cts/shard=$cases/shard$n.txt" >"$logdir/mkbootfs$n.log" 2>&1
    start=$SECONDS
    BOARD_PASS='vkcts: shard .* done' BOARD_FAIL='croi kernel: PANIC' "$RUN" "$work" "$logdir/shard$n.log" |
        tail -1 | sed "s/^/vectraos: vk-cts: board shard $n: /"
    echo "vectraos: vk-cts: board shard $n: $((SECONDS - start)) s, $(grep -ac "Test case '" "$logdir/shard$n.log" || true) cases begun"
    rm -rf "$work"
done
