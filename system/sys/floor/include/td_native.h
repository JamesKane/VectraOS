// SPDX-License-Identifier: BSD-3-Clause

// What Swift reaches in the native runtime's assembly (entry/<arch>.S)
// and C (runtime.c). System calls are croi/syscall.h's (D45), whose
// inline assembly Swift reaches through the CroiSyscall module.

#pragma once
#include <stdint.h>
#include "shared.h"  // croi_topology_page_t
#include <croi/syscall.h>

// The floor's one lock, for the C and the Swift below Sys alike (Swift's
// RuntimeLock is this): Sys.Lock's design over croi's futexes. 0 free, 1 held,
// 2 held with waiters. Not reentrant; no owner, no priority lending.
typedef uint32_t td_lock_t;
static inline void td_lock_acquire(td_lock_t *word) {
  uint32_t expected = 0;
  if (__atomic_compare_exchange_n(word, &expected, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
  while (__atomic_exchange_n(word, 2, __ATOMIC_ACQUIRE) != 0)
    croi_syscall(CROI_SYS_FUTEX_WAIT, (uint64_t)(uintptr_t)word, 2, 0, INT64_MAX, 0);
}
static inline void td_lock_release(td_lock_t *word) {
  if (__atomic_exchange_n(word, 0, __ATOMIC_RELEASE) == 2)
    croi_syscall(CROI_SYS_FUTEX_WAKE, (uint64_t)(uintptr_t)word, 1, 0, 0, 0);
}

// The calling thread's block (ThreadBlock in Thread.swift), through the
// thread pointer (FS, TPIDR_EL0, tp: on arm64 and rv64 the block is the
// 64 bytes below it); setting the thread pointer (not amd64's: croi sets
// FS's base for a system call).
void *td_thread_block(void);
void td_set_thread_pointer(void *tp);

// The CPUs a topology page (the vDSO's) counts.
static inline uint32_t td_topology_cpu_count(const void *page) {
  return ((const croi_topology_page_t *)page)->cpu_count;
}

// A topology page's record of what user code may use beyond the arch's
// baseline (D128, version 3): its tier, CROI_FEATURE_* bits and vector
// length. An older page has none: the baseline, tier 1.
static inline uint32_t td_topology_tier(const void *page) {
  const croi_topology_page_t *t = page;
  return t->version >= 3 ? t->tier : 1;
}
static inline uint64_t td_topology_features(const void *page) {
  const croi_topology_page_t *t = page;
  return t->version >= 3 ? t->features : 0;
}
static inline uint32_t td_topology_vector_bytes(const void *page) {
  const croi_topology_page_t *t = page;
  return t->version >= 3 ? t->vector_bytes : 0;
}

// The RAM the kernel manages, in bytes (version 4); 0 on an older page.
static inline uint64_t td_topology_memory_bytes(const void *page) {
  const croi_topology_page_t *t = page;
  return t->version >= 4 ? t->memory_bytes : 0;
}

// Whether timings mean something (version 5): hardware or KVM, not QEMU's
// TCG; 0 on an older page.
static inline uint32_t td_topology_timing_real(const void *page) {
  const croi_topology_page_t *t = page;
  return t->version >= 5 ? t->timing_real : 0;
}

// The program's ELF header (__ehdr_start): its program headers follow, in
// its first segment.
const void *td_image_header(void);

// amd64's I/O port instructions (in, out) of `width` bytes: 1, 2 or 4.
uint32_t td_port_in(uint16_t port, uint32_t width);
void td_port_out(uint16_t port, uint32_t width, uint32_t value);

// The runtime's per-process state (runtime.c): this process's handle, its
// root VMAR, its first thread's handle, the vDSO's base, and its clock and
// topology page (functions' addresses, or 0).
extern uint32_t td_runtime_process_self;
extern uint32_t td_runtime_vmar_root;
extern uint32_t td_runtime_thread_self;
extern uint64_t td_runtime_vdso_base;
extern uint64_t td_runtime_vdso_clock;
extern uint64_t td_runtime_vdso_topology;
// The UTC page's address (D48), mapped read only at start; 0 without one.
extern uint64_t td_runtime_utc_page;
// The record of the objects the program was linked with (croi_link_map_t,
// processargs.h, D124), on the top of its first stack; 0 for a static
// program.
extern uint64_t td_runtime_link_map;
// UTC now, in nanoseconds since the Unix epoch: the monotonic clock until
// the time service publishes UTC in a page (D48, V2's item 5).
int64_t td_utc_now(void);

// The buffers the bootstrap message is read into (runtime.c): 64 KiB and 64
// handles, a channel's most.
enum : uint64_t { TD_BOOTSTRAP_BYTES = 65536, TD_BOOTSTRAP_HANDLES = 64 };
uint8_t *td_bootstrap_bytes(void);
uint32_t *td_bootstrap_handles(void);

// C's environment, the program's initializers, and the exit handlers
// (runtime.c).
extern char **environ;
void td_run_initializers(void);
void td_run_exit_handlers(void);

// The program's own entry: Swift's @main emits it.
int main(int argc, char **argv);

