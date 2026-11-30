#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# The cases the report runs (vk-cts(8), D205): the subset's groups, taken from
# the CTS's own mustpass lists (mustpass/main/vk-default, fetched by
# fetch.sh), thinned so that a boot runs a part of every corner of the subset
# and the whole of it runs in a few boots: at most PER_GROUP cases of each
# group of three names (dEQP-VK.api.copy_and_blit.core, say), then at most
# PER_FAMILY of each group of two (dEQP-VK.api.copy_and_blit), each evenly
# spaced through the group. A group with fewer cases runs whole. The same
# rule makes the same list from the same mustpass, so the list isn't kept: it
# is written here, beside its shards. Growing the subset is raising these.
#
#   ports/vk-cts/cases.sh OUTDIR [PER_GROUP [SHARD_SIZE [PER_FAMILY]]]
#     OUTDIR/cases.txt        every case, in the mustpass's order
#     OUTDIR/shardNN.txt      at most SHARD_SIZE cases a file (NN from 00), dealt in turn
#     OUTDIR/shards           the number of shards
#     OUTDIR/smoke.txt        the cases of dEQP-VK.info and dEQP-VK.api.smoke, which the boot test runs
#   PER_GROUP defaults to 5, SHARD_SIZE to 120 and PER_FAMILY to 100; "all"
#   for PER_GROUP or PER_FAMILY keeps every case.
#
# The subset's groups, as the mustpass names them: info, api, memory, compute
# and pipeline.monolithic whole; renderpasses.dynamic_rendering (the CTS's
# dynamic rendering tests are a group of its render pass tests); and
# synchronization.basic.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MUST="${VECTRAOS_PORTS:-$ROOT/.cache/ports}/vk-cts/external/vulkancts/mustpass/main/vk-default"
out=${1:?usage: cases.sh OUTDIR [PER_GROUP [SHARD_SIZE [PER_FAMILY]]]}
per=${2:-5}
size=${3:-120}
family=${4:-100}

[[ -d "$MUST" ]] || { echo "vectraos: vk-cts: not fetched: run ports/vk-cts/fetch.sh" >&2; exit 1; }
mkdir -p "$out"
rm -f "$out"/shard*.txt

# thin NAMES CAP: each group of NAMES names (after dEQP-VK) cut to CAP cases, evenly spaced: case j of g stays
# where floor(j*cap/g) is a new number.
thin() {
    awk -F. -v names="$1" -v cap="$2" '
        { key = $1; for (i = 2; i <= names + 1; i++) key = key "." $i; k[NR] = key; line[NR] = $0; n[key]++ }
        END {
            for (i = 1; i <= NR; i++) {
                g = n[k[i]]; j = seen[k[i]]++
                if (cap == "all" || g <= cap || j == 0 || int(j * cap / g) != int((j - 1) * cap / g)) print line[i]
            }
        }'
}

{
    cat "$MUST/info.txt" "$MUST/api.txt" "$MUST/memory.txt" "$MUST/compute.txt" "$MUST/pipeline/monolithic.txt"
    grep '^dEQP-VK\.renderpasses\.dynamic_rendering\.' "$MUST/renderpasses.txt"
    grep '^dEQP-VK\.synchronization\.basic\.' "$MUST/synchronization.txt"
} | thin 3 "$per" | thin 2 "$family" >"$out/cases.txt"

# Cases are dealt to the shards in turn, not cut in runs: a family of slow cases (memory.pipeline_barrier's, about
# 10 s each under TCG) is spread over every shard instead of filling one past its boot's limit.
n=$(( ($(wc -l <"$out/cases.txt") + size - 1) / size ))
awk -v n="$n" -v out="$out" '
    { print > sprintf("%s/shard%02d.txt", out, (NR - 1) % n) }
    END { print n > (out "/shards") }' "$out/cases.txt"
grep -E '^dEQP-VK\.(info\.|api\.smoke\.)' "$out/cases.txt" >"$out/smoke.txt"
echo "vectraos: vk-cts: $(wc -l <"$out/cases.txt" | tr -d ' ') cases in $(cat "$out/shards") shards (at most $per a group, $family a family, $size a shard) in $out"
