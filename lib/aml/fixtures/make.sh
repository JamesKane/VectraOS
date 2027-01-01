#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Compiles test.asl to fixtures.h with iasl. The result is committed, so the
# build needs no iasl.
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
iasl -p "$out/test" test.asl >"$out/log" || { cat "$out/log"; exit 1; }
{
    echo '// SPDX-License-Identifier: BSD-2-Clause'
    echo '// Made by make.sh from test.asl.'
    echo '#pragma once'
    echo '#include <stdint.h>'
    echo '// clang-format off'
    echo 'static const uint8_t fixture_dsdt[] = {'
    od -An -v -tx1 "$out/test.aml" | sed 's/ \([0-9a-f][0-9a-f]\)/ 0x\1,/g; s/^ /    /'
    echo '};'
} >fixtures.h
rm -r "$out"
