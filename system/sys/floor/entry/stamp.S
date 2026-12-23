// SPDX-License-Identifier: BSD-3-Clause

// The stamp of the kernel interface a program was built for (linkmap(6)): the first 64 bits of the SHA-256 of
// kernel-athanor/tests/abi-golden.txt, which the build defines as ATH_ABI_STAMP. Assembly because Swift can't emit a note. Included by what every
// program's first instructions are in (the floor's and backend/bare's); the linker keeps a note section whatever refers to it. The loader reads it.
// A library has the note alone (ATH_ABI_NOTE_ONLY): it may make system calls of its own, and be loaded from a volume (hotreload(2)).
.section .note.athanor.abi, "a", %note
.balign 4
.long 8, 8, 0x101
.asciz "athanor"
abi_stamp:
.quad ATH_ABI_STAMP

#ifndef ATH_ABI_NOTE_ONLY
// td_abi_stamp(): this program's own.
.section .text.td_abi_stamp, "ax"
.globl td_abi_stamp
td_abi_stamp:
#if defined(__aarch64__)
  adrp x0, abi_stamp
  add x0, x0, :lo12:abi_stamp
  ldr x0, [x0]
#else
  mov abi_stamp(%rip), %rax
#endif
  ret
#endif
