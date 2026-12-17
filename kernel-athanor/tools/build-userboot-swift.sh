#!/usr/bin/env bash
# Builds userboot (user/userboot/swift) in Embedded Swift for one arch: one ELF at the start of user space.
#   tools/build-userboot-swift.sh arm64|amd64 OUT.elf
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tc="${ATHANOR_TOOLCHAIN_BIN:-$HOME/Library/Developer/Toolchains/swift-6.4.0-RELEASE.xctoolchain/usr/bin}"
arch="$1"; out="$2"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
case "$arch" in
  arm64) triple=aarch64-none-none-elf; extra=(); cextra=() ;;
  amd64) triple=x86_64-unknown-none-elf; extra=(-Xcc -mno-sse -Xcc -mno-mmx -Xcc -mno-red-zone); cextra=(-mgeneral-regs-only -mno-red-zone) ;;
  *) echo "unknown arch $arch" >&2; exit 2 ;;
esac
src="$here/user/userboot/swift"
"$tc/clang" -target $triple -ffreestanding -c "$src/call_$arch.S" -o "$tmp/call.o"
"$tc/clang" -target $triple ${cextra[@]+"${cextra[@]}"} -ffreestanding -fno-builtin -O2 -c "$src/rt.c" -o "$tmp/rt.o"
"$tc/swiftc" -target $triple -enable-experimental-feature Embedded -enable-experimental-feature Extern -parse-as-library -wmo -Osize -module-name Userboot \
  -Xfrontend -function-sections -Xfrontend -disable-stack-protector ${extra[@]+"${extra[@]}"} -c "$src/Main.swift" -o "$tmp/main.o"
# 128 GiB + 64 KiB: Crucible.userBase and a little (the first granule stays unmapped).
"$tc/ld.lld" -nostdlib -static --gc-sections -z max-page-size=4096 -z common-page-size=4096 -z noseparate-code --no-rosegment --image-base=0x2000010000 -e _start \
  -o "$out" "$tmp/call.o" "$tmp/rt.o" "$tmp/main.o"
