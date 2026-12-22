// SPDX-License-Identifier: BSD-3-Clause

// Athanor's system calls for what runs beneath Sys: the floor's C and
// Swift and the libc's C, one inline function a call. The numbers, kinds,
// rights and the register convention are abi.h's (man/2/ath-intro). In C
// because Swift has no inline assembly. The calls with a short frame
// (ipc_call, ipc_recv, ipc_reply_recv) aren't here: the floor makes none.

#pragma once
#include <athanor/abi.h>
#include <stdint.h>

typedef struct {
  uint64_t status;  // ATH_OK or another ath_status
  uint64_t r1, r2, r3, r4;
} td_ath_result_t;

static inline td_ath_result_t td_ath(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4,
                                     uint64_t a5) {
#if defined(__aarch64__)
  register uint64_t x8 __asm__("x8") = number;
  register uint64_t x0 __asm__("x0") = a0;
  register uint64_t x1 __asm__("x1") = a1;
  register uint64_t x2 __asm__("x2") = a2;
  register uint64_t x3 __asm__("x3") = a3;
  register uint64_t x4 __asm__("x4") = a4;
  register uint64_t x5 __asm__("x5") = a5;
  __asm__ volatile("svc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4) : "r"(x5), "r"(x8) : "memory", "cc");
  return (td_ath_result_t){x0, x1, x2, x3, x4};
#elif defined(__x86_64__)
  uint64_t rax = number, rdi = a0, rsi = a1, rdx = a2;
  register uint64_t r10 __asm__("r10") = a3;
  register uint64_t r8 __asm__("r8") = a4;
  register uint64_t r9 __asm__("r9") = a5;
  __asm__ volatile("syscall"
                   : "+a"(rax), "+D"(rdi), "+S"(rsi), "+d"(rdx), "+r"(r8)
                   : "r"(r10), "r"(r9)
                   : "rcx", "r11", "memory", "cc");
  return (td_ath_result_t){rax, rdi, rsi, rdx, r8};
#else
#error "Athanor has no such arch"
#endif
}

static inline uint64_t td_ath_close(uint64_t handle) { return td_ath(ATH_CALL_CAP_CLOSE, handle, 0, 0, 0, 0, 0).status; }

// mem_create: `pages` zeroed pages, each made when it is touched.
static inline td_ath_result_t td_ath_mem_create(uint64_t pages) {
  return td_ath(ATH_CALL_MEM_CREATE, pages, 0, 0, 0, 0, 0);
}

// vm_map, vm_unmap, vm_protect: `prot` is 1 read, 2 write, 4 execute. A
// `hint` of 0 is the lowest free address.
enum : uint64_t { TD_PROT_READ = 1, TD_PROT_WRITE = 2 };
static inline td_ath_result_t td_ath_vm_map(uint64_t domain, uint64_t memory, uint64_t offset, uint64_t length,
                                            uint64_t hint, uint64_t prot) {
  return td_ath(ATH_CALL_VM_MAP, domain, memory, offset, length, hint, prot);
}
static inline uint64_t td_ath_vm_unmap(uint64_t domain, uint64_t address, uint64_t length) {
  return td_ath(ATH_CALL_VM_UNMAP, domain, address, length, 0, 0, 0).status;
}
static inline uint64_t td_ath_vm_protect(uint64_t domain, uint64_t address, uint64_t length, uint64_t prot) {
  return td_ath(ATH_CALL_VM_PROTECT, domain, address, length, prot, 0, 0).status;
}

// signal_create, signal_raise, signal_wait: a deadline of 0 is none, and
// TD_POLL doesn't wait (ATH_WOULD_BLOCK if no bit of the mask is set). A
// wait takes the bits it returns.
enum : uint64_t { TD_POLL = 1 };
static inline td_ath_result_t td_ath_signal_create(void) { return td_ath(ATH_CALL_SIGNAL_CREATE, 0, 0, 0, 0, 0, 0); }
static inline uint64_t td_ath_signal_raise(uint64_t signal, uint64_t bits) {
  return td_ath(ATH_CALL_SIGNAL_RAISE, signal, bits, 0, 0, 0, 0).status;
}
static inline td_ath_result_t td_ath_signal_wait(uint64_t signal, uint64_t mask, uint64_t deadline) {
  return td_ath(ATH_CALL_SIGNAL_WAIT, signal, mask, deadline, 0, 0, 0);
}
// doorbell's RING: raises the bits the doorbell was made with.
static inline uint64_t td_ath_doorbell_ring(uint64_t doorbell) {
  return td_ath(ATH_CALL_DOORBELL, 1, doorbell, 0, 0, 0, 0).status;
}

// Whether `memory` is a Memory of at least `pages` pages that whoever gave
// it can't take away (resizable) or never fill (paged): one to map.
static inline bool td_ath_mem_whole(uint64_t memory, uint64_t pages) {
  td_ath_result_t r = td_ath(ATH_CALL_CAP_INFO, memory, 0, 0, 0, 0, 0);
  return r.status == ATH_OK && r.r1 == ATH_KIND_MEMORY && (r.r3 >> 60 & 3) == 0 && (r.r3 << 4 >> 4) >= pages;
}

// addr_wait: a deadline of 0 is none.
static inline uint64_t td_ath_addr_wait(const uint32_t *word, uint32_t expected, uint64_t deadline) {
  return td_ath(ATH_CALL_ADDR_WAIT, (uint64_t)(uintptr_t)word, expected, deadline, 0, 0, 0).status;
}
static inline uint64_t td_ath_addr_wake(const uint32_t *word, uint64_t count) {
  return td_ath(ATH_CALL_ADDR_WAKE, (uint64_t)(uintptr_t)word, count, 0, 0, 0, 0).r1;
}

static inline td_ath_result_t td_ath_thread_create(uint64_t domain, uint64_t sched, uint64_t entry, uint64_t sp,
                                                   uint64_t arg, uint64_t tls) {
  return td_ath(ATH_CALL_THREAD_CREATE, domain, sched, entry, sp, arg, tls);
}
static inline uint64_t td_ath_thread_start(uint64_t thread) {
  return td_ath(ATH_CALL_THREAD_START, thread, 0, 0, 0, 0, 0).status;
}
static inline void td_ath_yield(void) { td_ath(ATH_CALL_SCHED, 3, 0, 0, 0, 0, 0); }

// log_write: at most 256 bytes to the console, for a domain with the LOG
// authority.
static inline uint64_t td_ath_log_write(const void *bytes, uint64_t length) {
  return td_ath(ATH_CALL_LOG_WRITE, (uint64_t)(uintptr_t)bytes, length, 0, 0, 0, 0).status;
}

static inline td_ath_result_t td_ath_random(void) { return td_ath(ATH_CALL_RANDOM, 0, 0, 0, 0, 0, 0); }

// Ends the process. A domain ends when it is killed, not with its last
// thread, so a program ends by killing its own.
[[noreturn]] static inline void td_ath_domain_exit(uint64_t domain, uint64_t code) {
  for (;;) td_ath(ATH_CALL_DOMAIN_KILL, domain, code, 0, 0, 0, 0);
}

// A fault on purpose: the process can go no further and can't say why.
[[noreturn]] static inline void td_trap(void) { __builtin_trap(); }

// A word of the support page, which the kernel maps read only into every
// domain (abi.h's ATH_SUPPORT_*): the kernel changes some of them.
static inline uint64_t td_support(uint64_t word) {
  return __atomic_load_n((const uint64_t *)(uintptr_t)ATH_SUPPORT_ADDRESS + word, __ATOMIC_RELAXED);
}

// The CPU's counter, which the clock is read from without a call.
static inline uint64_t td_counter(void) {
#if defined(__aarch64__)
  uint64_t v;
  __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(v));
  return v;
#else
  uint32_t low, high;
  __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
  return (uint64_t)high << 32 | low;
#endif
}
