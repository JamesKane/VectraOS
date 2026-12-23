// SPDX-License-Identifier: BSD-3-Clause

// A native process's first instructions, and what else Swift can't emit
// (see amd64.S for why these are assembly).

// _start(startup block): the first thread's one argument.
.section .text._start, "ax"
.globl _start
_start:
  mov x29, #0
  mov x30, #0
  bl td_start
  brk #0

// td_thread_block(): the 64 bytes below TPIDR_EL0 (ELF TLS, variant I, is
// above it: Thread.swift), or 0 where the thread has no thread pointer.
.section .text.td_thread_block, "ax"
.globl td_thread_block
td_thread_block:
  mrs x0, tpidr_el0
  cbz x0, 1f
  sub x0, x0, #64
1:ret

// td_image_header(): the program's ELF header, mapped with its first segment.
.section .text.td_image_header, "ax"
.globl td_image_header
td_image_header:
  adrp x0, __ehdr_start
  add x0, x0, :lo12:__ehdr_start
  ret

// td_thread_leave(domain, stack, length, ended): vm_unmap, a store and
// addr_wake, then thread_exit, using no stack. The kernel keeps every
// register but the results (x0 to x4) over these calls.
.section .text.td_thread_leave, "ax"
.globl td_thread_leave
td_thread_leave:
  mov x9, x3
  cbz x1, 1f
  mov x8, #7
  svc #0
1:cbz x9, 2f
  mov w10, #1
  stlr w10, [x9]
  mov x0, x9
  mov x1, #-1
  mov x8, #15
  svc #0
2:mov x0, #0
  mov x8, #12
  svc #0
  b 2b

#include "stamp.S"
