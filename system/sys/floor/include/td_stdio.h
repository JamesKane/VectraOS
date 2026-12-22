// SPDX-License-Identifier: BSD-3-Clause

// A process's descriptors on the one ring (D46): each descriptor a parent
// gives a child is one byte-stream ring (ring.h's BYTE_STREAM), one way, in
// a Memory of its own. The child sleeps on one Signal for all of them, and
// each side rings the other through a Doorbell, whose end tells the other
// that it has gone. The startup block's entries of type TD_START_FD, with
// the argument td_stdio_arg(fd, part), are:
//   0  a Memory holding the ring, which the child reads (the parent writes);
//   1  or one the child writes (the parent reads): one of 0 and 1;
//   2  the child's Signal (WAIT and RAISE), once, as fd 0's whether or not
//      there is an fd 0;
//   3  the child's Doorbell on the parent's Signal.
// The k-th descriptor given, counted from 0 in the order of their numbers,
// has two bits of the child's Signal, which the parent's Doorbell for it
// raises: TD_STDIO_RING(k), and TD_STDIO_GONE(k) once the parent lets go.
//
// stdin is fd 0 and stdout fd 1; stderr is fd 2, or stdout's when a parent
// gives no fd 2. The floor attaches what it's given at start (stdio.c), up
// to TD_STDIO_FDS descriptors below TD_STDIO_FD_LIMIT; Sys's ChildStdio is
// the parent's side. A process given no fd 1 writes stdout to the console.
//
// A write to a descriptor whose reader has gone is Plan 9's: the process is
// sent the note `sys: write on closed pipe`, which it dies of unless it has
// a handler that takes it (td_native.h's td_note).

#pragma once
#include <stdint.h>

enum : uint64_t {
  TD_STDIO_SLOT_SIZE = 256,
  TD_STDIO_SLOTS = 16,
  TD_STDIO_RING_SIZE = 8192,  // a descriptor's Memory: its ring alone
  TD_STDIO_FORMAT = 0x4f494453,  // "SDIO"
};

enum : uint32_t {
  TD_STDIO_MEMORY_IN = 0,
  TD_STDIO_MEMORY_OUT = 1,
  TD_STDIO_SIGNAL = 2,
  TD_STDIO_BELL = 3,
  TD_STDIO_PARTS = 8,  // an argument's low 3 bits are the part, the rest the fd
  TD_STDIO_FDS = 16,      // what a parent may give
  TD_STDIO_ENTRIES = 32,  // and with the ends of the process's pipes: two bits of the Signal each
  TD_STDIO_FD_LIMIT = 64,
};

static inline uint32_t td_stdio_arg(uint32_t fd, uint32_t part) { return fd * TD_STDIO_PARTS + part; }

// The bits of a Signal the k-th of its descriptors has: rung, and gone.
static inline uint64_t td_stdio_ring(uint32_t k) { return 1ull << k; }
static inline uint64_t td_stdio_gone(uint32_t k) { return 1ull << (32 + k); }

// What td_stdio_put_fd did.
enum : int32_t {
  TD_STDIO_OK = 0,
  TD_STDIO_NONE = -1,    // no such descriptor, or not one the process writes (any more)
  TD_STDIO_CLOSED = -2,  // its reader has gone
};

// The floor's side (stdio.c). td_stdio_start takes the handles at start;
// the rest return false (or -1) for a descriptor the process wasn't given.
void td_stdio_start(void);
// Whether the process was given `fd`, and if so whether it reads it.
bool td_stdio_has(int32_t fd, bool *reads);
// Writes all of `bytes` to `fd`, sleeping while its ring is full. A reader
// that has gone, before the write or during it, is TD_STDIO_CLOSED, and
// what is left isn't written; what was written before it went is no error.
int32_t td_stdio_put_fd(int32_t fd, const void *bytes, uint64_t n);
// The same as a program's write: with the reader gone it raises the note,
// so it returns only to a process whose handler took it. False if not all
// was written.
bool td_stdio_write_fd(int32_t fd, const void *bytes, uint64_t n);
// Up to `n` bytes of `fd`, sleeping until some come; 0 at its end (its
// writer's end mark, or its writer gone, after what it wrote), -1 if fd
// isn't one the process reads.
int64_t td_stdio_read_fd(int32_t fd, void *buffer, uint64_t n);
// `fd`'s end mark (a descriptor the process writes), once: no more is
// written to it.
void td_stdio_end_fd(int32_t fd);
// A pipe: one ring, read as `read_fd` and written as `write_fd`, both this
// process's; false if it couldn't be made (no memory, or no free entry).
bool td_stdio_pipe(int32_t read_fd, int32_t write_fd);
// Closes `fd`: its reader reads its end, or its writer finds it closed,
// and the number is free again.
void td_stdio_close_fd(int32_t fd);
// stdout (fd 1) and stdin (fd 0).
bool td_stdio_write(const void *bytes, uint64_t n);
int64_t td_stdio_read(void *buffer, uint64_t n);
// Every written descriptor's end mark, at exit.
void td_stdio_end(void);
