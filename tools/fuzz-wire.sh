#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes the wire decoder with libFuzzer, guided by coverage. Needs ./vx test to
# have run once, for the generated headers. Usage:
#   tools/fuzz-wire.sh [seconds] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-600}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/wire
mkdir -p $out/corpus
flags="-std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1"
for m in wire sys abi rt sysfake; do
    d=lib/$m
    [ $m = abi ] && d=kernel/abi
    flags="$flags -I$d/include"
    [ ! -d $d/host ] || flags="$flags -I$d/host"
done
flags="$flags -Ibuild/debug/gen/node/include -Ibuild/debug/gen/wiretest/include"
sources="lib/wire/codec.c lib/wire/rpc.c lib/sysfake/fake.c"
# The seeds are the test's valid messages.
$llvm/clang $flags -fsanitize=address,undefined $sources tests/m3/wire/test_fuzz.c -o $out/seeds
$out/seeds $out/corpus
$llvm/clang $flags -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all \
    $sources tests/m3/wire/fuzz_wire.c -o $out/fuzz
$out/fuzz -max_total_time="$seconds" -max_len=4096 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/corpus
