#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes lib/gatewire, then lib/noise, with libFuzzer (M05-1 §7). Usage:
#   tools/fuzz-gatewire.sh [seconds each] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-300}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/gatewire
mkdir -p $out/corpus $out/noise
flags="-std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1 -Ilib/gatewire/include -Ilib/noise/include
    -Ilib/crypto/include -Ilib/sha256/include -Ilib/rt/include
    -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all"
noise="lib/noise/noise.c lib/crypto/util.c lib/crypto/x25519.c lib/crypto/chacha.c
    lib/crypto/hkdf.c lib/sha256/sha256.c"
# shellcheck disable=SC2086
$llvm/clang $flags lib/gatewire/frame.c lib/gatewire/record.c lib/gatewire/trust.c $noise \
    tests/m5/gatewire/fuzz_gatewire.c -o $out/fuzz
# shellcheck disable=SC2086
$llvm/clang $flags $noise tests/m5/gatewire/fuzz_noise.c -o $out/fuzz-noise
$out/fuzz -max_total_time="$seconds" -max_len=4096 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/corpus
$out/fuzz-noise -max_total_time="$seconds" -max_len=256 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/noise
