// SPDX-License-Identifier: BSD-2-Clause
// The user runtime (system §2): what a program linked with urt has. It defines
// _start, panic_write and panic_halt; the program defines vx_main, and its
// return value ends the domain.
#pragma once
#include <rt/export.h>
#include <rt/format.h>
#include <stddef.h>
#include <sys/sys.h>
#include <urt/startup.h>

int vx_main(void);

// What the program's own start code calls: runs main and ends the domain.
VX_EXPORT [[noreturn]] void urt_start(const struct vx_startup *start, int (*main_fn)(void));

// ---- what the launcher gave ----

VX_EXPORT struct handle vx_self(void); // the program's domain
// The first handle of a type, or none. It stays the runtime's: do not close it.
VX_EXPORT struct handle vx_startup_handle(enum vx_startup_type type);
VX_EXPORT const char *vx_arg(unsigned i); // nullptr past the last; 0 is the program's name

// Every record of the startup block, in order. False past the last. The handles
// stay the runtime's.
struct vx_startup_entry {
    enum vx_startup_type type;
    uint16_t arg;
    uint32_t flags;
    struct handle handle;
};
VX_EXPORT bool vx_startup_entry(unsigned i, struct vx_startup_entry *out);
VX_EXPORT const char *vx_startup_name(unsigned i); // nullptr past the last
VX_EXPORT const char *vx_cwd(void);
VX_EXPORT bool vx_startup_sealed(void);

// ---- ending (system §7.2) ----

// Leaves the message for whoever started the program, cut at
// VX_EXIT_MESSAGE_MAX; vx_exits also ends the domain.
VX_EXPORT void vx_exit_message(const char *message);
VX_EXPORT [[noreturn]] void vx_exits(uint64_t code, const char *message);

// ---- notes (system §7.2) ----

// From now on a note sent to this program is handed to `handler`, one at a
// time, on a thread of the runtime's own. A program that has not called this
// ends at its first note, with the note as its exit message. note is good
// during the call. Once; VX_UNSUPPORTED if the program was given no notes.
VX_EXPORT enum vx_status vx_notify(void (*handler)(const char *note));

// One line in the log, cut at VX_LOG_TEXT.
VX_EXPORT [[gnu::format(printf, 1, 2)]] void vx_print(const char *fmt, ...);

// ---- the heap ----

// Zeroed, 16-byte aligned; nullptr if there is no memory. Safe among threads.
VX_EXPORT void *vx_alloc(size_t size);
VX_EXPORT void vx_free(void *p); // nullptr does nothing

// ---- threads ----

struct vx_thread {
    struct handle handle;
    struct handle exited; // a wait set watching the thread, for join
    uint64_t id;
    unsigned slot; // of its stack
    size_t size;
    uint64_t tls; // the thread pointer, which the loader is told is gone
};

struct vx_thread_options {
    uint32_t priority; // 0: the first thread's
    size_t stack_size; // 0: 64 KiB
};

// Starts a thread on a timeshare context of its own, with a stack below an
// unmapped guard and its own _Thread_local data. options may be null.
VX_EXPORT enum vx_status vx_thread_spawn(struct vx_thread *t, int (*run)(void *), void *arg,
                                         const struct vx_thread_options *options);
// Sleeps until the thread has ended, however it did, gives its stack back and
// returns its exit code: what run did. One joiner.
VX_EXPORT int vx_thread_join(struct vx_thread *t);
// The calling thread's id, without a system call after the first time.
VX_EXPORT uint64_t vx_thread_id(void);
