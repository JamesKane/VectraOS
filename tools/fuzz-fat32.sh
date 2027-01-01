#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes the FAT32 map, then the envelope and manifest decoders, with libFuzzer
# (M05-3 §7). Usage:
#   tools/fuzz-fat32.sh [seconds each] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-300}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/fat32
mkdir -p $out/corpus $out/envelope
flags="-std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1 -Ilib/fat32/include -Ilib/image/include
    -Ilib/slot/include -Ilib/sha256/include -Ilib/rt/include
    -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all"
slot="lib/slot/record.c lib/slot/manifest.c lib/slot/disk.c lib/slot/envelope.c
    lib/sha256/sha256.c"
# shellcheck disable=SC2086
$llvm/clang $flags lib/fat32/map.c lib/image/image.c $slot tests/m5/fat32/fuzz_fat32.c -o $out/fuzz
# shellcheck disable=SC2086
$llvm/clang $flags $slot tests/m5/fat32/fuzz_envelope.c -o $out/fuzz-envelope
$out/fuzz -max_total_time="$seconds" -max_len=4096 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/corpus
$out/fuzz-envelope -max_total_time="$seconds" -max_len=4096 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/envelope
