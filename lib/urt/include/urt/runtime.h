// SPDX-License-Identifier: BSD-2-Clause
// The user runtime (system §2): what a program linked with urt has. It defines
// _start, panic_write and panic_halt; the program defines vx_main, and its
// return value ends the domain.
#pragma once
#include <rt/format.h>
#include <stddef.h>
#include <sys/sys.h>
#include <urt/startup.h>

int vx_main(void);

// ---- what the launcher gave ----

struct handle vx_self(void); // the program's domain
// The first handle of a type, or none. It stays the runtime's: do not close it.
struct handle vx_startup_handle(enum vx_startup_type type);
const char *vx_arg(unsigned i); // nullptr past the last; 0 is the program's name

// One line in the log, cut at VX_LOG_TEXT.
[[gnu::format(printf, 1, 2)]] void vx_print(const char *fmt, ...);

// ---- the heap ----

// Zeroed, 16-byte aligned; nullptr if there is no memory. Safe among threads.
void *vx_alloc(size_t size);
void vx_free(void *p); // nullptr does nothing

// ---- threads ----

struct vx_thread {
    struct handle handle;
    struct handle exited; // a wait set watching the thread, for join
    uint64_t id;
    unsigned slot; // of its stack
    size_t size;
};

struct vx_thread_options {
    uint32_t priority; // 0: the first thread's
    size_t stack_size; // 0: 64 KiB
};

// Starts a thread on a timeshare context of its own, with a stack below an
// unmapped guard and its own _Thread_local data. options may be null.
enum vx_status vx_thread_spawn(struct vx_thread *t, int (*run)(void *), void *arg,
                               const struct vx_thread_options *options);
// Sleeps until the thread has ended, however it did, gives its stack back and
// returns its exit code: what run did. One joiner.
int vx_thread_join(struct vx_thread *t);
// The calling thread's id, without a system call after the first time.
uint64_t vx_thread_id(void);
