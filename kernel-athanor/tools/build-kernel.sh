#!/usr/bin/env bash
# Builds the Athanor kernel image for QEMU virt (AArch64) as ONE Embedded Swift module (DF-5) that
# compiles lib/ring's Memory.swift and lib/object as sources, plus the assembly. Output:
# build/kernel/athanor.elf. Extra Swift sources (e.g. a fixture) may be given after `--`.
#   tools/build-kernel.sh [--board] [--lse] [-- extra.swift ...]
# --board: for a machine whose RAM below 4 GiB is firmware's (the Orange Pi 6 Plus): RAM_BASE 0x1_0000_0000, entered by a
# loader (boot/stub.c) at EL2 with a handoff. Output build/kernel-board/athanor.elf. The default is QEMU virt's -kernel.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tc="${ATHANOR_TOOLCHAIN_BIN:-$HOME/Library/Developer/Toolchains/swift-6.4.0-RELEASE.xctoolchain/usr/bin}"
board=""; [ "${1:-}" = "--board" ] && { board=1; shift; }
out="${ATHANOR_OUT:-$here/build/kernel${board:+-board}}"; mkdir -p "$out"
if [ -n "$board" ]; then ram=0x100000000; userpa=0x140000000; adef=(-DBOARD); sdef=(-D BOARD); else ram=0x40000000; userpa=0x80000000; adef=(); sdef=(); fi
lse=""; lsecpu=""; [ "${1:-}" = "--lse" ] && { lse="-Xcc -march=armv8.1-a+lse"; lsecpu="-target-cpu apple-m1"; [ -n "$board" ] && lsecpu="-target-cpu cortex-a720"; shift; }
extra=(); if [ "${1:-}" = "--" ]; then shift; extra=("$@"); fi
cflags=(-target aarch64-none-none-elf -mgeneral-regs-only -ffreestanding -O2 -DRAM_BASE=$ram -DUSER_PA=$userpa ${adef[@]+"${adef[@]}"} -I "$here/kernel/include")
for s in start arch warm rt user user_ipc abi_test vm_test thread_test thread_mc; do "$tc/clang" "${cflags[@]}" -c "$here/kernel/arch/arm64/$s.S" -o "$out/$s.o"; done
# shellcheck disable=SC2086
"$tc/swiftc" -target aarch64-none-none-elf -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes \
  -parse-as-library -wmo -Osize -strict-memory-safety -Werror StrictMemorySafety -Werror EmbeddedRestrictions \
  -Wwarning PerformanceHints -enforce-exclusivity=unchecked -Xfrontend -function-sections -Xfrontend -disable-stack-protector -module-name Kernel ${sdef[@]+"${sdef[@]}"} ${KERNEL_SDEFS:-} \
  -Xcc -mgeneral-regs-only $lse $lsecpu -I "$here/kernel/include" \
  -c "$here"/lib/ring/src/Memory.swift "$here"/lib/object/src/*.swift "$here"/lib/memory/src/*.swift "$here"/lib/stream/src/*.swift "$here"/kernel/core/*.swift "$here"/kernel/crucible/arm64/*.swift "$here"/kernel/src/*.swift ${extra[@]+"${extra[@]}"} \
  -o "$out/kernel.o"
"$tc/ld.lld" -nostdlib --gc-sections --defsym=RAM_BASE=$ram -T "$here/kernel/arch/arm64/link.ld" -o "$out/athanor.elf" \
  ${KERNEL_LD_EXTRA:-} "$out/start.o" "$out/arch.o" "$out/warm.o" "$out/rt.o" "$out/user.o" "$out/user_ipc.o" "$out/abi_test.o" "$out/vm_test.o" "$out/thread_test.o" "$out/thread_mc.o" "$out/kernel.o"
echo "built $out/athanor.elf"
