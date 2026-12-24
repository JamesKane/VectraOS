// SPDX-License-Identifier: BSD-3-Clause

// The floor's interface for what can't import its Swift module (M6e): Sys
// built as tier 1's full Swift, which can't import an Embedded
// module, and C. The floor (system/sys/floor) defines them; tier 0's
// Embedded Swift uses the same ones, so Sys has one source for both tiers.
// Its other state (this process's Domain, environ) is td_native.h's.

#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Nanoseconds on the monotonic clock.
int64_t td_monotonic(void);

// Ends the process with `code`: the exit handlers, then stdout written out.
__attribute__((__noreturn__)) void td_exit(int64_t code);
// Ends the process saying why, as Plan 9's exits (D72): `message` (nil or
// empty: success) written, NUL-terminated and cut to TD_EXITS_MAX bytes
// with the NUL, to the status page its parent gave (HandleType.status),
// if any; then td_exit with 0 for none, a number below 256 as itself
// (what a code says alone), any other 1.
enum : uint64_t { TD_EXITS_MAX = 128 };  // Plan 9's ERRMAX
__attribute__((__noreturn__)) void td_exits(const char *message);

// The process's one note handler, for the notes it raises on itself
// (`sys: write on closed pipe`): called with the note's text on the thread
// that did what raised it, true if it takes the note and the process goes
// on. False if there is one already.
bool td_notify(bool (*handler)(const char *note));

// The handle the process was started with whose info in the startup block
// is `info` (its type, and its argument << 16), the caller's from then on;
// 0 if there was none or it was taken.
uint64_t td_startup_take(uint32_t info);
// The same handle left in the table, the process's still; 0 if there
// was none or it was taken.
uint64_t td_startup_peek(uint32_t info);
// How many handles the process was started with, and the info of the
// `i`th if it hasn't been taken (else 0).
size_t td_startup_count(void);
uint32_t td_startup_info(size_t i);

// stdout's bytes, gathered into lines and written to fd 1's ring if the
// process was given one (td_stdio.h), or else to the console (which takes
// them from a process with the LOG authority alone), and what's buffered
// written out (the floor's Stdout; stderr's writes flush). False if some
// weren't written because their reader has gone, and a note handler took
// the note.
bool td_stdout_write(const void *bytes, size_t n);
bool td_stdout_flush(void);
// A line with a severity (0x10 trace, 0x20 debug, 0x30 info, 0x40 warning,
// 0x50 error; Sys's Log, D209): the process's
// level (LOG, from the launcher; INFO without one), whether a severity is
// written, and a line written, marked W> or E> from warning up.
uint8_t td_log_level(void);
void td_log_set_level(uint8_t severity);
bool td_log_enabled(uint8_t severity);
void td_log_write(uint8_t severity, const void *text, size_t n);
// stderr's bytes (to fd 2's ring if the process was given one, else
// stdout's, flushed), and stdin's: fd 0's, or none, so 0, its end.
bool td_stderr_write(const void *bytes, size_t n);
ptrdiff_t td_stdin_read(void *buffer, size_t n);

// The program's arguments, kept for the process's life.
char **td_argv(int *argc);
// The names table (processargs's names: each namespace handle's path,
// by its argument), kept for the process's life.
char **td_startup_names(int *count);
// The directory the program was started in, an absolute path, kept for the
// process's life.
const char *td_startup_directory(void);

// Starts entry(arg) on a new thread with a stack of its own, its block and
// TLS on it, which it unmaps as it exits: 0 and the thread's handle (the
// caller's) in `*thread`, or an ath_status (5, no memory). And ends the
// calling thread; the last one ends the process.
int32_t td_thread_start(uint64_t *thread, void (*entry)(uintptr_t), uintptr_t arg);
__attribute__((__noreturn__)) void td_thread_exit(void);

// Waiting on a word, for the runtimes below Sys (M6f: tier 1's
// Synchronization.Mutex, the pthreads): 0 once woken, -20 if `*word` isn't
// `current`, -21 once `deadline` passes, -10 for an address that can't be
// waited on (or no room in the kernel for another waiter). Deadlines are
// on the monotonic clock; INT64_MAX never passes. A wait can end without a
// wake for it: look at the word again.
int32_t td_futex_wait(uint32_t *word, uint32_t current, int64_t deadline);
int32_t td_futex_wake(uint32_t *word, uint32_t count);

// Sleeps until `deadline`.
void td_sleep(int64_t deadline);

// The CPUs the kernel runs.
size_t td_cpu_count(void);
// What every CPU offers user code beyond the arch's baseline (D128): the
// tier (1 is the baseline, then 2 and 3), the CROI_FEATURE_* bits and the vector length in bytes (arm64 SVE's, rv64 vlenb; 0
// none). The kernel doesn't say yet: the baseline, 1, 0 and 0.
uint32_t td_cpu_tier(void);
uint64_t td_cpu_features(void);
uint32_t td_cpu_vector_bytes(void);
// The RAM the kernel manages, in bytes.
uint64_t td_memory_bytes(void);
// Whether timings mean something : 1 if so, 0 if not or if unknown, as
// it is yet.
uint32_t td_timing_real(void);

// CPUID's leaf `leaf`, subleaf `sub` (amd64; zeros elsewhere): eax, ebx,
// ecx, edx into out[0..3] (M6l: About this system's CPU model and clock).
void td_cpuid(uint32_t leaf, uint32_t sub, uint32_t *out);

#ifdef __cplusplus
}
#endif
