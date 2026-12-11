// SPDX-License-Identifier: BSD-3-Clause

// The debug-entry checks' C side (DebugEntrySuite.swift has the checks):
// only what Swift can't do. A MOV SS from memory a watchpoint covers, then
// SYSCALL or INT3, is inline assembly. The #DB the MOV SS leaves pending
// is delivered after the next instruction, so at the kernel entry's first
// instruction, in ring 0 (CVE-2018-8897). amd64 only.

#include <stdint.h>
#include <croi/syscall.h>

#if defined(__x86_64__)
// The selector loaded into SS; the watchpoint is on it.
static volatile uint16_t selector __attribute__((aligned(8)));

uint64_t debug_entry_selector_address(void) { return (uint64_t)(uintptr_t)&selector; }

// The probe's labels: after its MOV SS, and after the instruction after it.
extern char debug_entry_probe_moved[] __attribute__((visibility("hidden")));
extern char debug_entry_probe_shadow[] __attribute__((visibility("hidden")));

uint64_t debug_entry_probe_moved_address(void) { return (uint64_t)(uintptr_t)debug_entry_probe_moved; }
uint64_t debug_entry_probe_shadow_address(void) { return (uint64_t)(uintptr_t)debug_entry_probe_shadow; }

// A thread: int3 (the watchpoint armed), then MOV SS, a NOP and INT3, then
// thread_exit. The #DB comes in user mode; where it reports the thread
// says whether this CPU holds it over the instruction after MOV SS (real
// x86 and KVM do; QEMU's emulator delivers it at once, and a SYSCALL after
// it would never reach the kernel with it pending).
void debug_entry_probe(uint64_t argument) {
  (void)argument;
  __asm__ volatile("mov %%ss, %0" : "=m"(selector));
  __asm__ volatile("int3\n\t"
                   "mov %0, %%ss\n"
                   ".hidden debug_entry_probe_moved\n"
                   ".globl debug_entry_probe_moved\n"
                   "debug_entry_probe_moved:\n\t"
                   "nop\n"
                   ".hidden debug_entry_probe_shadow\n"
                   ".globl debug_entry_probe_shadow\n"
                   "debug_entry_probe_shadow:\n\t"
                   "int3\n\t"
                   "syscall\n\t"
                   "ud2"
                   :
                   : "m"(selector), "a"((uint64_t)CROI_SYS_THREAD_EXIT), "D"(0)
                   : "rcx", "r11", "memory");
}

// A thread: int3 (its debugger arms the watchpoint there), then MOV SS and
// SYSCALL, which is thread_exit.
void debug_entry_syscall(uint64_t argument) {
  (void)argument;
  __asm__ volatile("mov %%ss, %0" : "=m"(selector));
  __asm__ volatile("int3\n\t"
                   "mov %0, %%ss\n\t"
                   "syscall\n\t"
                   "ud2"
                   :
                   : "m"(selector), "a"((uint64_t)CROI_SYS_THREAD_EXIT), "D"(0)
                   : "rcx", "r11", "memory");
}

// A thread: int3 (the watchpoint armed), then MOV SS and INT3 (a second
// breakpoint, which its debugger resumes), then thread_exit.
void debug_entry_breakpoint(uint64_t argument) {
  (void)argument;
  __asm__ volatile("mov %%ss, %0" : "=m"(selector));
  __asm__ volatile("int3\n\t"
                   "mov %0, %%ss\n\t"
                   "int3\n\t"
                   "syscall\n\t"
                   "ud2"
                   :
                   : "m"(selector), "a"((uint64_t)CROI_SYS_THREAD_EXIT), "D"(0)
                   : "rcx", "r11", "memory");
}
#endif
