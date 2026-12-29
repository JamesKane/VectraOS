#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes the manifest parser and the set checks with libFuzzer, guided by
# coverage. Usage:
#   tools/fuzz-manifest.sh [seconds] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-600}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/manifest
mkdir -p $out/corpus
flags="-std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1 -Ilib/manifest/include -Ilib/textrec/include
    -Ilib/rt/include"
printf 'service a\nprogram a\nexport per-client\nrestart always\nstack 8\npriority 3\n\036service b\nprogram b\nuse a as c optional\ngrant a x y\nmount /a a/b after create\nenv N=v\n' >$out/corpus/set
printf "service a\nprogram p\napp A B\npreferences\narg 'x ''y'''\ndescribe a b\nuse fs\nmount /d fs\n" >$out/corpus/app
printf 'service log\nprogram log\nexport\nshutdown ctl sync\nearly\nresource mmio\ngroup system\nicon i\nsrv\nloads\npush\nuntil\n' >$out/corpus/all
$llvm/clang $flags -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all \
    lib/manifest/manifest.c lib/manifest/set.c lib/textrec/textrec.c lib/rt/format.c \
    tests/m3/manifest/fuzz_manifest.c -o $out/fuzz
$out/fuzz -max_total_time="$seconds" -max_len=4096 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/corpus
