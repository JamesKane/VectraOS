#!/usr/bin/env bash
# Builds the Athanor kernel image for amd64 (QEMU q35 under edk2, entered by the loader's Athanor profile): ONE Embedded Swift module
# (the core, the amd64 Crucible, the amd64 harness) plus the assembly. LINK_BASE is 0x1_0000_0000, as arm64's --board. Output:
# $ATHANOR_OUT/athanor.elf (a static PIE linked at 4 GiB, for the loader to put anywhere). Extra Swift sources may follow `--`.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tc="${ATHANOR_TOOLCHAIN_BIN:-$HOME/Library/Developer/Toolchains/swift-6.4.0-RELEASE.xctoolchain/usr/bin}"
out="${ATHANOR_OUT:-$here/build/kernel-amd64}"; mkdir -p "$out"
ram=0x100000000
extra=(); if [ "${1:-}" = "--" ]; then shift; extra=("$@"); fi
cflags=(-target x86_64-unknown-none-elf -mno-red-zone -mgeneral-regs-only -fPIE -ffreestanding -O2 -I "$here/kernel/include")
for s in start arch warm trap ap abi_test vm_test thread_test thread_mc; do "$tc/clang" "${cflags[@]}" -c "$here/kernel/arch/amd64/$s.S" -o "$out/$s.o"; done
# Every function begins at a multiple of 32 (2^5): unaligned, a change elsewhere moved the call path in memory, and its time by several per cent.
# At 64, reading small files with every core busy was 5 % slower on the Orange Pi 6 Plus; at 32, 2 %.
"$tc/swiftc" -target x86_64-unknown-none-elf -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes \
  -parse-as-library -wmo -Osize -strict-memory-safety -Werror StrictMemorySafety -Werror EmbeddedRestrictions \
  -Wwarning PerformanceHints -enforce-exclusivity=unchecked -Xfrontend -function-sections -Xfrontend -disable-stack-protector -Xllvm -align-all-functions=5 -module-name Kernel ${KERNEL_SDEFS:-} \
  -Xcc -mno-red-zone -Xcc -mno-sse -Xcc -mno-mmx -Xcc -fPIE -I "$here/kernel/include" \
  -c "$here"/lib/ring/src/Memory.swift "$here"/lib/object/src/*.swift "$here"/lib/memory/src/*.swift \
  "$here"/kernel/core/*.swift "$here"/kernel/crucible/amd64/*.swift "$here"/kernel/src-amd64/*.swift \
  "$here"/kernel/src/Console.swift "$here"/kernel/src/Log.swift "$here"/kernel/src/HandoffReport.swift "$here"/kernel/src/AbiTest.swift "$here"/kernel/src/VmTest.swift "$here"/kernel/src/Userboot.swift "$here"/kernel/src/WatchdogReport.swift "$here"/kernel/src/PanicRecord.swift ${extra[@]+"${extra[@]}"} \
  -o "$out/kernel.o"
"$tc/ld.lld" -nostdlib --gc-sections -pie --no-dynamic-linker -z max-page-size=4096 -z norelro --defsym=LINK_BASE=$ram -T "$here/kernel/arch/amd64/link.ld" -o "$out/athanor.elf" \
  "$out/start.o" "$out/arch.o" "$out/warm.o" "$out/trap.o" "$out/abi_test.o" "$out/vm_test.o" "$out/thread_test.o" "$out/ap.o" "$out/thread_mc.o" "$out/kernel.o"
echo "built $out/athanor.elf"
