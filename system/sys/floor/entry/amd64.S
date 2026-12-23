// SPDX-License-Identifier: BSD-3-Clause

// A native process's first instructions, and what else Swift can't emit.
// Assembly because nothing else can be: _start is entered with no frame to
// return to (and amd64 C code expects to have been called). System calls
// are td_ath.h's inline assembly; the stack guard is lib/rt's.

// _start(startup block): the first thread's one argument.
.section .text._start, "ax"
.globl _start
_start:
  xor %ebp, %ebp
  and $-16, %rsp
  call td_start
  ud2

// td_thread_block(): the calling thread's block (ThreadBlock, Thread.swift),
// whose first word is its own address: the kernel loads FS's base with it
// (thread_create's last argument), and %fs:0 reads it back.
.section .text.td_thread_block, "ax"
.globl td_thread_block
td_thread_block:
  mov %fs:0, %rax
  ret

// td_image_header(): the program's ELF header, mapped with its first segment.
.section .text.td_image_header, "ax"
.globl td_image_header
td_image_header:
  lea __ehdr_start(%rip), %rax
  ret

// td_thread_leave(domain, stack, length, ended): vm_unmap, a store and
// addr_wake, then thread_exit, using no stack. The kernel keeps every
// register but the results (rax, rdi, rsi, rdx, r8) over these calls, and
// the instruction itself takes rcx and r11.
.section .text.td_thread_leave, "ax"
.globl td_thread_leave
td_thread_leave:
  mov %rcx, %r9
  test %rsi, %rsi
  jz 1f
  mov $7, %eax
  syscall
1:test %r9, %r9
  jz 2f
  movl $1, (%r9)
  mov %r9, %rdi
  mov $-1, %rsi
  mov $15, %eax
  syscall
2:xor %edi, %edi
  mov $12, %eax
  syscall
  jmp 2b

// td_port_in(port, width) and td_port_out(port, width, value): the I/O
// port instructions, for ports the process requested (ioports_request);
// width 1, 2 or 4.
.section .text.td_port_in, "ax"
.globl td_port_in
td_port_in:
  mov %edi, %edx
  xor %eax, %eax
  cmp $1, %esi
  je 1f
  cmp $2, %esi
  je 2f
  in %dx, %eax
  ret
1:in %dx, %al
  ret
2:in %dx, %ax
  ret

.section .text.td_port_out, "ax"
.globl td_port_out
td_port_out:
  mov %edx, %eax
  mov %edi, %edx
  cmp $1, %esi
  je 1f
  cmp $2, %esi
  je 2f
  out %eax, %dx
  ret
1:out %al, %dx
  ret
2:out %ax, %dx
  ret

#include "stamp.S"
