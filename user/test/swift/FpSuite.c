// SPDX-License-Identifier: BSD-3-Clause

// A thread's x87 and SSE state on amd64, for FpSuite.swift. In C because
// the registers are read and written by instructions Swift can't say
// (fnstenv, stmxcsr) and long double, x87's 80 bits, is C's.

#include <stdint.h>
#include <td_ath.h>

extern uint64_t td_runtime_domain, td_runtime_sched;

// What a thread found in its registers before it ran anything else.
struct fp_start {
  uint32_t ended;
  uint32_t mxcsr;
  uint32_t environment[7];  // fnstenv's: control, status and tag words, then the last instruction's
};

// A thread's first instructions: rdi is its struct fp_start. No runtime
// and no stack: nothing has touched a register.
__asm__(
    ".text\n"
    "fp_suite_entry:\n"
    "  fnstenv 8(%rdi)\n"
    "  stmxcsr 4(%rdi)\n"
    "  movl $1, (%rdi)\n"
    "  mov $-1, %rsi\n"
    "  mov $15, %eax\n"  // addr_wake
    "  syscall\n"
    "1:xor %edi, %edi\n"
    "  mov $12, %eax\n"  // thread_exit
    "  syscall\n"
    "  jmp 1b\n");
extern const char fp_suite_entry[];
_Static_assert(ATH_CALL_ADDR_WAKE == 15 && ATH_CALL_THREAD_EXIT == 12, "the calls fp_suite_entry makes");

static uint64_t words(const struct fp_start *s) {
  return (s->environment[0] & 0xffff) | (uint64_t)(s->environment[2] & 0xffff) << 16 | (uint64_t)s->mxcsr << 32;
}

// The control word, the tag word << 16 and MXCSR << 32: this thread's now,
// and a new thread's at its first instruction (0: it couldn't be started).
uint64_t fp_suite_mine(void) {
  struct fp_start s;
  __asm__ volatile("fnstenv %0; fldenv %0; stmxcsr %1" : "=m"(s.environment), "=m"(s.mxcsr));
  return words(&s);
}
uint64_t fp_suite_new(void) {
  static struct fp_start s;
  s.ended = 0;
  td_ath_result_t made = td_ath_thread_create(td_runtime_domain, td_runtime_sched, (uint64_t)(uintptr_t)fp_suite_entry, 0,
                                              (uint64_t)(uintptr_t)&s, 0);
  if (made.status != 0 || td_ath_thread_start(made.r1) != 0) return 0;
  while (__atomic_load_n(&s.ended, __ATOMIC_ACQUIRE) == 0) td_ath_addr_wait(&s.ended, 0, 0);
  td_ath_close(made.r1);
  return words(&s);
}

// Whether this function's frame is where the ABI puts it, a multiple of
// 16: what aligned vector loads and stores of locals rely on.
__attribute__((noinline)) int fp_suite_aligned(void) { return ((uintptr_t)__builtin_frame_address(0) & 15) == 0; }

// 1 + 2^-40 - 1 in long double: 2^-40, or 0 when x87 rounds to single
// precision's 24 bits.
int fp_suite_extended(void) {
  volatile long double one = 1, small = 0x1p-40L;
  volatile long double sum = one + small;
  return sum - one == small;
}
// The same with the control word's precision field set to single: whether
// the processor (or its emulator) does what the field says.
int fp_suite_precision_honoured(void) {
  uint16_t kept, single;
  __asm__ volatile("fnstcw %0" : "=m"(kept));
  single = kept & ~0x300;
  __asm__ volatile("fldcw %0" : : "m"(single));
  int extended = fp_suite_extended();
  __asm__ volatile("fnclex; fldcw %0" : : "m"(kept));
  return !extended;
}
