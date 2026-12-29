#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes the Node server with libFuzzer, guided by coverage. Needs ./vx test to
# have run once, for the generated headers. Usage:
#   tools/fuzz-node.sh [seconds] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-600}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/node
mkdir -p $out/corpus
flags="-std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1"
for m in node queue ring check wire sys abi rt sysfake; do
    d=lib/$m
    [ $m = abi ] && d=kernel/abi
    flags="$flags -I$d/include"
    [ ! -d $d/host ] || flags="$flags -I$d/host"
done
flags="$flags -Ibuild/debug/gen/node/include"
sources="lib/node/tree.c lib/node/watch.c lib/node/server.c lib/node/client.c
    lib/wire/codec.c lib/wire/rpc.c lib/sysfake/fake.c lib/rt/format.c"
# The seeds are random scripts and real requests.
$llvm/clang $flags -fsanitize=address,undefined $sources tests/m3/node/test_fuzz.c -o $out/seeds
$out/seeds $out/corpus
$llvm/clang $flags -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all \
    $sources tests/m3/node/fuzz_node.c -o $out/fuzz
$out/fuzz -max_total_time="$seconds" -max_len=4096 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/ $out/corpus
