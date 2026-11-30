#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# The shaders of the cases the report runs, as SPIR-V made on this machine
# (vk-cts(8), D205; D55: SPIR-V is made on the host, so no compiler is on
# the device). The CTS's own vk-build-programs, built here with glslang and
# SPIRV-Tools from the pinned sources (host tools, D4), runs the cases' shader
# programs through them and writes each one's SPIR-V and an index
# (.cache/ports/vk-cts-programs, which bootfs's lib/vk-cts/vulkan/prebuilt is
# made from), so that deqp-vk on the device finds each by its name in the
# archive and compiles nothing.
#
#   ports/vk-cts/programs.sh [PER_GROUP [SHARD_SIZE [PER_FAMILY]]]
#     the arguments are cases.sh's: the cases whose programs are made
#
# Needs cmake, ninja and a C++17 compiler. The host build is in build/vk-cts-host
# (VK_CTS_HOST_BUILD overrides), the case lists in build/vk-cts-cases.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PORTS="${VECTRAOS_PORTS:-$ROOT/.cache/ports}"
CTS="$PORTS/vk-cts"
BUILD="${VK_CTS_HOST_BUILD:-$ROOT/build/vk-cts-host}"
CASES="$ROOT/build/vk-cts-cases"
OUT="$PORTS/vk-cts-programs"
JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"

say() { echo "vectraos: vk-cts: $*"; }

[[ -e "$CTS/framework/platform/vectraos/tcuVectraosPlatform.cpp" ]] || { echo "vectraos: vk-cts: not fetched and patched: run fetch.sh and apply-patches.sh" >&2; exit 1; }

# The generated Vulkan files are the CTS's own, committed in it; the one Python script a build runs is replaced by
# patch 0002's qpReleaseInfo.inl, so PYTHON_EXECUTABLE only has to name something.
if [[ ! -f "$BUILD/build.ninja" ]]; then
    say "configuring the host build in $BUILD"
    cmake -S "$CTS" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release -DDEQP_TARGET=null -DDEQP_DISABLE_VK_VIDEO_TESTS=ON -DPYTHON_EXECUTABLE=/usr/bin/false >"$BUILD.configure.log" 2>&1 \
        || { tail -20 "$BUILD.configure.log" >&2; exit 1; }
fi
say "building vk-build-programs"
ninja -C "$BUILD" -j "$JOBS" vk-build-programs >"$BUILD.build.log" 2>&1 || { tail -30 "$BUILD.build.log" >&2; exit 1; }

"$HERE/cases.sh" "$CASES" "$@" >/dev/null
rm -rf "$OUT"
mkdir -p "$OUT"
# It runs where the CTS's data are (the build copies them beside it), its log (TestResults.qpa) there. -t 1.3: the layer implements Vulkan 1.3.
work=$(mktemp -d "${TMPDIR:-/tmp}/vk-cts-programs.XXXXXX")
trap 'rm -rf "$work"' EXIT
( cd "$BUILD/external/vulkancts/modules/vulkan" && ./vk-build-programs -d "$OUT" -t 1.3 -n "$(paste -sd, "$CASES/cases.txt")" ) | tail -3
# Amber's Vulkan wrappers: its CMake writes them with a Python script from the headers (host tool, D4); the device build
# compiles them where they are.
GEN="$PORTS/vk-cts-generated"
rm -rf "$GEN"
mkdir -p "$GEN"
cp "$BUILD"/vk-wrappers-*.h "$BUILD"/vk-wrappers-*.inc "$GEN/"
say "$(ls "$OUT" | wc -l | tr -d ' ') files, $(du -sk "$OUT" | cut -f1) KiB in $OUT"
