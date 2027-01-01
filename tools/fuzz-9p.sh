#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes the 9P codec and an export's server with libFuzzer. Usage:
#   tools/fuzz-9p.sh [seconds] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-300}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/9p
mkdir -p $out/corpus
gen=build/debug/gen/node/include
[ -f $gen/node/node.h ] || { echo "fuzz-9p: run ./vx test first (no $gen)" >&2; exit 1; }
# shellcheck disable=SC2086
$llvm/clang -std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1 -Ilib/ninep/include \
    -Ilib/nineexport/include -Ilib/node/include -I$gen -Ilib/wire/include -Ilib/rt/include \
    -Ilib/urt/include -Ilib/sys/include -Ilib/abi/include -Ikernel/abi/include \
    -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all \
    lib/ninep/ninep.c lib/nineexport/export.c tests/m5/ninep/fuzz_ninep.c -o $out/fuzz
$out/fuzz -max_total_time="$seconds" -max_len=16384 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/corpus
