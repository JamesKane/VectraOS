// SPDX-License-Identifier: BSD-3-Clause

// A thread's x87, SSE and AVX state on amd64, for FpSuite.swift. In C
// because the registers are read and written by instructions Swift can't
// say (fnstenv, stmxcsr, vmovups around a system call) and long double,
// x87's 80 bits, is C's.

#include <immintrin.h>
#include <stdint.h>
#include <string.h>
#include <td_ath.h>

int64_t td_monotonic(void);
extern uint64_t td_runtime_domain, td_runtime_sched;

// What a thread found in its registers before it ran anything else.
struct fp_start {
  uint32_t ended;
  uint32_t mxcsr;
  uint32_t environment[7];  // fnstenv's: control, status and tag words, then the last instruction's
  uint32_t vector[16][8];   // ymm0 to ymm15
};

// A thread's first instructions: rdi is its struct fp_start. No runtime
// and no stack: nothing has touched a register.
__asm__(
    ".text\n"
    "fp_suite_entry:\n"
    "  fnstenv 8(%rdi)\n"
    "  stmxcsr 4(%rdi)\n"
    ".irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n"
    "  vmovups %ymm\\n, 36+32*\\n(%rdi)\n"
    ".endr\n"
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
static struct fp_start new_start;
uint64_t fp_suite_new(void) {
  memset(&new_start, 0xff, sizeof new_start);
  new_start.ended = 0;
  td_ath_result_t made = td_ath_thread_create(td_runtime_domain, td_runtime_sched, (uint64_t)(uintptr_t)fp_suite_entry, 0,
                                              (uint64_t)(uintptr_t)&new_start, 0);
  if (made.status != 0 || td_ath_thread_start(made.r1) != 0) return 0;
  while (__atomic_load_n(&new_start.ended, __ATOMIC_ACQUIRE) == 0) td_ath_addr_wait(&new_start.ended, 0, 0);
  td_ath_close(made.r1);
  return words(&new_start);
}
_Static_assert(__builtin_offsetof(struct fp_start, vector) == 36, "where fp_suite_entry stores ymm0");

// How many of the 128 lanes of the last new thread's ymm registers were not zero.
int fp_suite_new_lanes(void) {
  int n = 0;
  for (int i = 0; i < 16; i++)
    for (int j = 0; j < 8; j++) n += new_start.vector[i][j] != 0;
  return n;
}

// What a round loads, and what it finds after its wait.
struct fp_state {
  uint32_t vector[16][8];
  uint32_t mxcsr, pad[3];
  long double x87;
};

// The states threads keep. `last` is the thread each core ran a round of
// last, so a round that finds another's there shared the core with it.
enum { CORES = 256 };
static uint32_t last[CORES];
static uint32_t moved, shared;

static uint32_t core(void) {
  uint32_t a = 1, b, c = 0, d;
  __asm__ volatile("cpuid" : "+a"(a), "=b"(b), "+c"(c), "=d"(d));
  return b >> 24;  // the APIC id
}

// Loads every register with thread `id`'s values, waits in the kernel or
// spins, and stores what they are then. One block: nothing the compiler
// makes can use them in between.
static void hold(const struct fp_state *in, struct fp_state *out, uint64_t call, uint64_t a0, uint64_t a1, uint64_t a2,
                 uint64_t spins) {
  __asm__ volatile(
      ".irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n"
      "  vmovups 32*\\n(%[in]), %%ymm\\n\n"
      ".endr\n"
      "  ldmxcsr 512(%[in])\n"
      "  fldt 528(%[in])\n"
      "  test %[spins], %[spins]\n"
      "  jz 2f\n"
      "1:pause\n"
      "  dec %[spins]\n"
      "  jnz 1b\n"
      "  jmp 3f\n"
      "2:syscall\n"
      "3:fstpt 528(%[out])\n"
      "  stmxcsr 512(%[out])\n"
      ".irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n"
      "  vmovups %%ymm\\n, 32*\\n(%[out])\n"
      ".endr\n"
      : "+a"(call), "+D"(a0), "+S"(a1), "+d"(a2), [spins] "+r"(spins)
      : [in] "r"(in), [out] "r"(out)
      : "rcx", "r8", "r9", "r10", "r11", "memory", "cc", "ymm0", "ymm1", "ymm2", "ymm3", "ymm4", "ymm5", "ymm6", "ymm7", "ymm8",
        "ymm9", "ymm10", "ymm11", "ymm12", "ymm13", "ymm14", "ymm15");
}
_Static_assert(__builtin_offsetof(struct fp_state, mxcsr) == 512 && __builtin_offsetof(struct fp_state, x87) == 528, "hold's offsets");

// One thread (`id` from 1): rounds until `rounds` are done and, over all
// the threads, one has moved to another core and one has followed another
// on a core, or `most` are. How many values were not its own.
uint64_t fp_suite_keep(uint32_t id, uint32_t rounds, uint32_t most) {
  uint64_t wrong = 0;
  uint32_t before = core(), nobody = 0;
  for (uint32_t r = 0; r < most; r++) {
    if (r >= rounds && __atomic_load_n(&moved, __ATOMIC_RELAXED) && __atomic_load_n(&shared, __ATOMIC_RELAXED)) break;
    struct fp_state in = {0}, out = {0};
    for (uint32_t i = 0; i < 16; i++)
      for (uint32_t j = 0; j < 8; j++) in.vector[i][j] = id << 24 | (r & 0xfff) << 8 | i << 4 | j | 8;
    // Now and then the upper halves are as vzeroupper leaves them, a
    // state the processor may leave out of what it saves.
    if (r % 5 == 4)
      for (uint32_t i = 0; i < 16; i++) memset(&in.vector[i][4], 0, 16);
    in.mxcsr = 0x1f80 | (id & 3) << 13;  // a rounding mode
    in.x87 = (long double)id + r;
    if (r % 16 == 15)
      hold(&in, &out, 0, 0, 0, 0, 20000);  // its slice may end here
    else if (r % 2)
      hold(&in, &out, ATH_CALL_ADDR_WAIT, (uint64_t)(uintptr_t)&nobody, 0, td_monotonic() + 100000, 0);
    else
      hold(&in, &out, ATH_CALL_SCHED, 3, 0, 0, 0);  // yield
    uint32_t mode = 0x1f80;
    __asm__ volatile("ldmxcsr %0" : : "m"(mode));
    for (uint32_t i = 0; i < 16; i++)
      for (uint32_t j = 0; j < 8; j++) wrong += out.vector[i][j] != in.vector[i][j];
    wrong += (out.mxcsr & ~0x3f) != in.mxcsr;
    wrong += out.x87 != in.x87;
    uint32_t now = core();
    if (now != before) __atomic_store_n(&moved, 1, __ATOMIC_RELAXED);
    before = now;
    uint32_t other = __atomic_exchange_n(&last[now], id, __ATOMIC_RELAXED);
    if (other != 0 && other != id) __atomic_store_n(&shared, 1, __ATOMIC_RELAXED);
  }
  return wrong;
}
int fp_suite_moved(void) { return moved; }
int fp_suite_shared(void) { return shared; }

// Whether this function's frame is where the ABI puts it, a multiple of
// 16: what aligned vector loads and stores of locals rely on.
__attribute__((noinline)) int fp_suite_aligned(void) { return ((uintptr_t)__builtin_frame_address(0) & 15) == 0; }

// Instructions of the baseline (D52): AVX, and F16C's half floats there
// and back. The compiler was told of both, or this doesn't build.
#if !defined(__AVX__) || !defined(__F16C__)
#error "programs are built for the baseline, which has AVX and F16C"
#endif
int fp_suite_baseline(void) {
  volatile float seed = 1.5f;
  __m256 a = _mm256_set_ps(8, 7, 6, 5, 4, 3, 2, 1);
  __m256 sum = _mm256_mul_ps(_mm256_add_ps(a, _mm256_set1_ps(seed)), _mm256_set1_ps(2));
  __m256 back = _mm256_cvtph_ps(_mm256_cvtps_ph(sum, _MM_FROUND_TO_NEAREST_INT));
  float lanes[8];
  _mm256_storeu_ps(lanes, back);
  int right = 0;
  for (int i = 0; i < 8; i++) right += lanes[i] == (float)(i + 1) * 2 + 3;
  return right;
}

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
