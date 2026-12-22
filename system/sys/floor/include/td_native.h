// SPDX-License-Identifier: BSD-3-Clause

// What the floor's Swift and the libc's C reach in the native runtime's
// assembly (entry/<arch>.S) and C (runtime.c). System calls are td_ath.h's.

#pragma once
#include <stdint.h>
#include <processargs.h>  // croi_link_map_t (linkmap(6))
#include "td_ath.h"

// The floor's one lock, for the C and the Swift below Sys alike (Swift's
// RuntimeLock is this): Sys.Lock's design over addr_wait. 0 free, 1 held,
// 2 held with waiters. Not reentrant; no owner, no priority lending.
typedef uint32_t td_lock_t;
static inline void td_lock_acquire(td_lock_t *word) {
  uint32_t expected = 0;
  if (__atomic_compare_exchange_n(word, &expected, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
  while (__atomic_exchange_n(word, 2, __ATOMIC_ACQUIRE) != 0) td_ath_addr_wait(word, 2, 0);
}
static inline void td_lock_release(td_lock_t *word) {
  if (__atomic_exchange_n(word, 0, __ATOMIC_RELEASE) == 2) td_ath_addr_wake(word, 1);
}

// The calling thread's block (ThreadBlock in Thread.swift), through the
// thread pointer: FS's base on amd64, where the block's first word is its
// own address; on arm64 the block is the 64 bytes below TPIDR_EL0. The
// kernel loads the thread pointer thread_create was given each time the
// thread runs, so nothing sets it here. 0 on arm64 for a thread made
// without one (amd64 faults).
uintptr_t td_thread_block(void);

// Ends the calling thread, and first, if `stack` isn't 0, unmaps the
// `length` bytes there that it runs on; if `ended` isn't null, stores 1 to
// it and wakes its waiters. Assembly: past the unmap or the store the
// stack is no longer this thread's.
[[noreturn]] void td_thread_leave(uint64_t domain, uint64_t stack, uint64_t length, uint32_t *ended);

// The program's ELF header (__ehdr_start): its program headers follow, in
// its first segment.
const void *td_image_header(void);

// amd64's I/O port instructions (in, out) of `width` bytes: 1, 2 or 4.
uint32_t td_port_in(uint16_t port, uint32_t width);
void td_port_out(uint16_t port, uint32_t width, uint32_t value);

// The runtime's per-process state (runtime.c): this process's Domain, the
// SchedContext its threads run on, and the startup block's address.
extern uint64_t td_runtime_domain;
extern uint64_t td_runtime_sched;
extern uint64_t td_runtime_startup;
// The record of the objects the program was linked with (croi_link_map_t,
// processargs.h, linkmap(6)), on the top of its first stack; 0 for a
// program that needs no libraries.
extern uint64_t td_runtime_link_map;
// UTC now, in nanoseconds since the Unix epoch; the monotonic clock where
// the machine has no clock to say.
int64_t td_utc_now(void);

// The startup block's handle types the floor takes for itself (Sys's
// HandleType, system/sys/api/Startup.swift, has them all). TD_START_LINK_MAP's
// value is the record's address, not a handle.
enum : uint32_t {
  TD_START_FD = 1,  // stdio.c's, whose argument is td_stdio_arg's
  TD_START_STATUS = 4,
  TD_START_DOMAIN = 6,
  TD_START_SCHED = 7,
  TD_START_LINK_MAP = 15,
};

// A line's severities (Sys's Log.Severity).
enum : uint8_t {
  TD_LOG_TRACE = 0x10,
  TD_LOG_DEBUG = 0x20,
  TD_LOG_INFO = 0x30,
  TD_LOG_WARNING = 0x40,
  TD_LOG_ERROR = 0x50,
};

// Raises the note `text` on the calling thread, as the kernel does in Plan 9
// for what a program did itself: its handler (td_floor.h's td_notify) is
// called, and td_note returns if it takes the note. Without a handler, or
// if it doesn't, the process ends there, with the note as its exit string:
// no exit handler runs, nothing buffered is written and nothing is said.
// In a handler, on that thread, a further note is dropped: what raised it
// has only failed.
void td_note(const char *text);
// The note of a write whose reader has gone.
void td_closed_pipe(void);
// The end of a process by a note (Start.swift).
[[noreturn]] void td_note_end(const char *text);

// What td_futex_wait returns besides 0 (td_floor.h).
enum : int32_t { TD_BAD_STATE = -20, TD_TIMED_OUT = -21, TD_BAD_ADDRESS = -10, TD_NO_MEMORY = -4 };

// C's environment, the program's initializers, and the exit handlers
// (runtime.c).
extern char **environ;
void td_run_initializers(void);
void td_run_exit_handlers(void);

// The program's own entry: Swift's @main emits it.
int main(int argc, char **argv);
