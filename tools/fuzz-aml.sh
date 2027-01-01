#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Fuzzes the AML interpreter, then the parser of its records, with libFuzzer. The
# interpreter's corpus starts from our fixtures and, where present, the board's
# tables. Usage:
#   tools/fuzz-aml.sh [seconds] [llvm-bin]
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-600}
llvm=${2:-${VX_LLVM_BIN:-/opt/homebrew/opt/llvm/bin}}
out=build/fuzz/aml
mkdir -p $out/corpus $out/records
for t in .cache/acpi/orangepi-6-plus/[DS]SDT*; do
    [ -f "$t" ] && cp "$t" $out/corpus/
done
sed -n '/{$/,/^};/s/0x\(..\),/\1/gp' lib/aml/fixtures/fixtures.h | xxd -r -p >$out/corpus/fixtures
flags="-std=c23 -O1 -g -D_GNU_SOURCE -DVX_DEBUG=1 -Ilib/aml -Ilib/aml/include
    -Ilib/acpidev/include -Ilib/rt/include -Ilib/devrec/include -Ilib/pci/include
    -Ilib/textrec/include -Ikernel/abi/include
    -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all"
$llvm/clang $flags lib/aml/space.c lib/aml/value.c lib/aml/exec.c lib/acpidev/gather.c \
    lib/acpidev/read.c tests/m6/aml/fuzz_aml.c -o $out/fuzz
$llvm/clang $flags lib/acpidev/read.c lib/devrec/grant.c tests/m6/aml/fuzz_acpidev.c \
    lib/pci/pci.c -o $out/fuzz-records
$out/fuzz -max_total_time="$seconds" -max_len=262144 -timeout=10 -rss_limit_mb=2048 \
    -print_final_stats=1 -artifact_prefix=$out/ $out/corpus
$out/fuzz-records -max_total_time="$seconds" -max_len=4096 -timeout=10 -print_final_stats=1 \
    -artifact_prefix=$out/records- $out/records
