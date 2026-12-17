#!/usr/bin/env bash
# Builds the first user program for amd64 (user/userboot/start_amd64.S): one ELF at the start of user space.
#   tools/build-userboot-amd64.sh OUT.elf
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tc="${ATHANOR_TOOLCHAIN_BIN:-$HOME/Library/Developer/Toolchains/swift-6.4.0-RELEASE.xctoolchain/usr/bin}"
out="$1"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
"$tc/clang" -target x86_64-none-none-elf -ffreestanding -c "$here/user/userboot/start_amd64.S" -o "$tmp/start.o"
# 128 GiB + 64 KiB: Crucible.userBase and a little (the first granule stays unmapped).
"$tc/ld.lld" -nostdlib -static -z max-page-size=4096 -z common-page-size=4096 --image-base=0x2000000000 -Ttext=0x2000010000 -e _start -o "$out" "$tmp/start.o"
