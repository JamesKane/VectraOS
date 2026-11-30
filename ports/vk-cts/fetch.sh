#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# The Khronos Vulkan CTS (VK-GL-CTS, Apache-2.0) at its pinned release
# (vk-cts(8), D205), and the dependencies the subset needs, at the commits
# the release's own external/fetch_sources.py names (that script is Python,
# which this tree does not have). Into .cache/ports/vk-cts, with each
# dependency in the place the CTS's CMake looks (external/NAME/src), each
# checked against its pin; the CTS is tagged vectraos-base for
# apply-patches.sh. Idempotent: what is already there is checked, not
# fetched again.
#
#   ports/vk-cts/fetch.sh                  fetch what is missing
#   VK_CTS_MIRROR=DIR fetch.sh             the CTS from a local clone at the pin instead of GitHub
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PORTS="${VECTRAOS_PORTS:-$ROOT/.cache/ports}"
CTS="$PORTS/vk-cts"

say() { echo "vectraos: vk-cts: $*"; }
die() { echo "vectraos: vk-cts: $*" >&2; exit 1; }

# The release, vulkan-cts-1.4.5.5: its generated Vulkan headers are VK_HEADER_VERSION 341, as data/vulkan/vk.xml's.
CTS_TAG=vulkan-cts-1.4.5.5
CTS_PIN=15236af1b84662bbf9a88c6a44e7b064c3da290e

if [[ ! -d "$CTS/.git" ]]; then
    say "shallow-cloning the CTS $CTS_TAG"
    mkdir -p "$PORTS"
    git clone --quiet --depth=1 --branch="$CTS_TAG" "${VK_CTS_MIRROR:-https://github.com/KhronosGroup/VK-GL-CTS.git}" "$CTS"
fi
base=$(git -C "$CTS" rev-parse -q --verify vectraos-base || git -C "$CTS" rev-parse "$CTS_TAG^{commit}")
[[ "$base" == "$CTS_PIN" ]] || die "$CTS's $CTS_TAG is $base, but the pin is $CTS_PIN: refusing"
git -C "$CTS" tag -f vectraos-base "$CTS_PIN" >/dev/null
say "vk-cts at $CTS_PIN"

# pkg NAME URL SHA256: a release tarball's contents in external/NAME/src.
pkg() {
    local name=$1 url=$2 sum=$3 dest="$CTS/external/$1/src" tmp got
    if [[ ! -e "$dest/.vectraos-sha256" ]]; then
        say "fetching $name"
        tmp=$(mktemp -d "$PORTS/.fetch.XXXXXX")
        curl -fsSL "$url" -o "$tmp/pkg.tar.gz"
        got=$( (sha256sum "$tmp/pkg.tar.gz" 2>/dev/null || shasum -a 256 "$tmp/pkg.tar.gz") | cut -d' ' -f1)
        [[ "$got" == "$sum" ]] || { rm -rf "$tmp"; die "$name's tarball is $got, but the pin is $sum: refusing"; }
        mkdir -p "$dest"
        tar -xzf "$tmp/pkg.tar.gz" -C "$dest" --strip-components=1
        rm -rf "$tmp"
        echo "$sum" >"$dest/.vectraos-sha256"
    fi
    say "$name at $sum"
}

# dep NAME URL COMMIT: external/NAME/src at COMMIT.
dep() {
    local name=$1 url=$2 pin=$3 dest="$CTS/external/$1/src"
    if [[ ! -d "$dest/.git" ]]; then
        say "fetching $name $pin"
        mkdir -p "$dest"
        git -C "$dest" init --quiet
        git -C "$dest" fetch --quiet --depth=1 "$url" "$pin"
        git -C "$dest" checkout --quiet --detach FETCH_HEAD
    fi
    [[ "$(git -C "$dest" rev-parse HEAD)" == "$pin" ]] || die "$dest is not at $pin: refusing"
    say "$name at $pin"
}

dep spirv-tools https://github.com/KhronosGroup/SPIRV-Tools.git 8a67272ca6c266b21dd0a9548471756a237ebbef
dep spirv-headers https://github.com/KhronosGroup/SPIRV-Headers.git b824a462d4256d720bebb40e78b9eb8f78bbb305
dep glslang https://github.com/KhronosGroup/glslang.git 7a47e2531cb334982b2a2dd8513dca0a3de4373d
dep amber https://github.com/google/amber.git 9482448393f3f1f75067cc6ba8ad77fda48691c6
dep jsoncpp https://github.com/open-source-parsers/jsoncpp.git 9059f5cad030ba11d37818847443a53918c327b1
# zlib and libpng are the CTS's own fallbacks for a host without them (the host build, which makes the SPIR-V; the
# device build uses neither).
pkg zlib https://github.com/madler/zlib/releases/download/v1.2.13/zlib-1.2.13.tar.gz \
    b3a24de97a8fdbc835b9833169501030b8977031bcb54b3b3ac13740f846ab30
pkg libpng https://github.com/pnggroup/libpng/archive/refs/tags/v1.6.50.tar.gz \
    71158e53cfdf2877bc99bcab33641d78df3f48e6e0daad030afe9cb8c031aa46
[[ -e "$CTS/external/libpng/src/pnglibconf.h" ]] || cp "$CTS/external/libpng/src/scripts/pnglibconf.h.prebuilt" "$CTS/external/libpng/src/pnglibconf.h"
say "next: ports/vk-cts/apply-patches.sh"
