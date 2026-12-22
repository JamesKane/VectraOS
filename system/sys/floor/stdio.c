// SPDX-License-Identifier: BSD-3-Clause

// A process's descriptors on the one ring (D46), the child's side: each
// descriptor a parent gave as TD_START_FD parts (td_stdio.h) is one
// byte-stream ring, attached at start. A write goes into its ring,
// sleeping while it is full; a read takes what its ring holds, sleeping
// until some comes; end marks go out at exit (or td_stdio_end_fd). The
// parent's letting go of its Doorbell is that descriptor's end.
// In C because it is ring.h's, the ring's C implementation (lib/ring),
// under the floor, which runs beneath any Swift runtime; the floor's Swift
// calls it.
//
// Every descriptor sleeps on the process's one Signal, for its own bits
// (stdin's reader and stdout's writer may be different threads). The bits
// stay set until they are taken, and the ring's sleeper looks once more
// after saying it sleeps, so no wake is lost; one too many is only a look.
//
// A pipe (td_stdio_pipe, POSIX's pipe through FDIO) is the same thing with
// both ends here: one ring, mapped once, attached as each end. An end rings
// the other's bit itself, and tells it that it has gone by a word, so that
// neither needs a Doorbell. The ring is unmapped once both are closed.

#include <ring.h>

#include "td_floor.h"
#include "td_native.h"
#include "td_stdio.h"

typedef struct {
  int32_t fd;    // -1: a free entry; written last, under the table's lock
  bool reads;    // the process reads it (else writes it)
  bool ended;    // its end mark is written, or its end has come some other way
  bool pipe;     // one end of a pipe (td_stdio_pipe), not a parent's
  uint32_t gone;  // the other side has gone
  croi_ring_t ring;
  uint64_t bell;  // a parent's: the Doorbell that wakes it
  uint64_t base;  // the ring's mapping
  int partner;    // a pipe's other end's index, or -1 once it is closed
  td_lock_t lock;  // one thread at a time writes, reads or ends it: its ring has one producer, one consumer
} descriptor_t;

static struct {
  descriptor_t d[TD_STDIO_ENTRIES];
  unsigned count;
  uint64_t signal;  // what they all sleep on: the parent's gift, or made for the first pipe
} stdio;

// The table: which entries exist and their fd, partner and entry numbers. Taken
// briefly, to look an entry up or to make or free one, and never while asleep;
// an entry's own lock is taken before it, never after.
static td_lock_t table_lock;

static uint64_t take(uint32_t fd, uint32_t part) { return td_startup_take(TD_START_FD | td_stdio_arg(fd, part) << 16); }

static void let_go(uint64_t handle) {
  if (handle) td_ath_close(handle);
}

static bool attach_ring(descriptor_t *d, bool producer) {
  return croi_ring_attach(&d->ring, (uint8_t *)(uintptr_t)d->base, TD_STDIO_RING_SIZE, producer, TD_STDIO_SLOT_SIZE,
                          TD_STDIO_FORMAT, CROI_RING_BYTE_STREAM);
}

// Attaches `fd` if the parent gave it. It takes its place in the table, and
// so its bits, even if it doesn't hold together, when it is no descriptor.
static void attach(uint32_t fd) {
  uint64_t in = take(fd, TD_STDIO_MEMORY_IN), out = take(fd, TD_STDIO_MEMORY_OUT), bell = take(fd, TD_STDIO_BELL);
  if (!in && !out) return let_go(bell);
  uint64_t memory = in ? in : out;
  if (in && out) let_go(out);
  if (stdio.count == TD_STDIO_FDS) {
    let_go(memory);
    return let_go(bell);
  }
  descriptor_t *d = &stdio.d[stdio.count++];
  d->fd = -1;
  d->partner = -1;
  td_ath_result_t map = {.status = ATH_INVALID};
  if (stdio.signal && bell && td_ath_mem_whole(memory, TD_STDIO_RING_SIZE / 4096))
    map = td_ath_vm_map(td_runtime_domain, memory, 0, TD_STDIO_RING_SIZE, 0, TD_PROT_READ | TD_PROT_WRITE);
  let_go(memory);  // the mapping keeps it
  d->base = map.status == ATH_OK ? map.r1 : 0;
  d->reads = in != 0;
  if (!d->base || !attach_ring(d, !in)) {
    if (d->base) td_ath_vm_unmap(td_runtime_domain, d->base, TD_STDIO_RING_SIZE);
    return let_go(bell);
  }
  d->bell = bell;
  d->fd = (int32_t)fd;
}

void td_stdio_start(void) {
  stdio.signal = take(0, TD_STDIO_SIGNAL);
  for (uint32_t fd = 0; fd < TD_STDIO_FD_LIMIT; fd++) attach(fd);
}

static uint32_t index_of(const descriptor_t *d) { return (uint32_t)(d - stdio.d); }

// A free entry: one never used, or a closed one. The table's lock is held.
static descriptor_t *entry(const descriptor_t *not_this) {
  for (unsigned i = 0; i < stdio.count; i++)
    if (stdio.d[i].fd < 0 && &stdio.d[i] != not_this) return &stdio.d[i];
  if (stdio.count == TD_STDIO_ENTRIES) return 0;
  stdio.d[stdio.count].fd = -1;
  return &stdio.d[stdio.count++];
}

bool td_stdio_pipe(int32_t read_fd, int32_t write_fd) {
  if (read_fd < 0 || write_fd < 0) return false;
  td_ath_result_t memory = td_ath_mem_create(TD_STDIO_RING_SIZE / 4096);
  if (memory.status != ATH_OK) return false;
  td_ath_result_t map =
      td_ath_vm_map(td_runtime_domain, memory.r1, 0, TD_STDIO_RING_SIZE, 0, TD_PROT_READ | TD_PROT_WRITE);
  td_ath_close(memory.r1);  // the mapping keeps it
  if (map.status != ATH_OK) return false;
  bool ok = croi_ring_create((void *)(uintptr_t)map.r1, TD_STDIO_RING_SIZE, TD_STDIO_SLOT_SIZE, TD_STDIO_SLOTS,
                             TD_STDIO_FORMAT, CROI_RING_BYTE_STREAM);
  td_lock_acquire(&table_lock);
  if (ok && !stdio.signal) {
    td_ath_result_t signal = td_ath_signal_create();
    if (signal.status == ATH_OK) stdio.signal = signal.r1;
  }
  descriptor_t *r = ok && stdio.signal ? entry(0) : 0, *w = r ? entry(r) : 0;
  descriptor_t *ends[2] = {r, w};
  ok = w != 0;
  for (int i = 0; i < 2 && ok; i++) {
    descriptor_t *d = ends[i];
    d->reads = i == 0;
    d->ended = false;
    d->pipe = true;
    d->bell = 0;
    d->base = map.r1;
    d->partner = (int)index_of(ends[1 - i]);
    __atomic_store_n(&d->gone, 0, __ATOMIC_RELAXED);
    ok = attach_ring(d, i == 1);
  }
  if (ok) {
    __atomic_store_n(&r->fd, read_fd, __ATOMIC_RELEASE);
    __atomic_store_n(&w->fd, write_fd, __ATOMIC_RELEASE);
  }
  td_lock_release(&table_lock);
  if (!ok) td_ath_vm_unmap(td_runtime_domain, map.r1, TD_STDIO_RING_SIZE);
  return ok;
}

// The entry for `fd`, or none: a closed entry's number is -1, which is no descriptor.
static descriptor_t *find(int32_t fd) {
  if (fd < 0) return 0;
  td_lock_acquire(&table_lock);
  descriptor_t *found = 0;
  for (unsigned i = 0; i < stdio.count && !found; i++)
    if (stdio.d[i].fd == fd) found = &stdio.d[i];
  td_lock_release(&table_lock);
  return found;
}

// The entry for `fd` with its lock held, or none: it may be closed, and be
// another's, by the time its lock is free.
static descriptor_t *hold(int32_t fd) {
  for (;;) {
    descriptor_t *d = find(fd);
    if (!d) return 0;
    td_lock_acquire(&d->lock);
    if (__atomic_load_n(&d->fd, __ATOMIC_ACQUIRE) == fd) return d;
    td_lock_release(&d->lock);
  }
}

bool td_stdio_has(int32_t fd, bool *reads) {
  descriptor_t *d = find(fd);
  if (d && reads) *reads = d->reads;
  return d != 0;
}

// Takes what the Signal says of `d`, waiting until it says something
// (deadline 0) or not (TD_POLL).
static void take_bits(descriptor_t *d, uint64_t mask, uint64_t deadline) {
  td_ath_result_t r = td_ath_signal_wait(stdio.signal, mask, deadline);
  if (r.status == ATH_OK ? (r.r1 & td_stdio_gone(index_of(d))) != 0 : deadline != TD_POLL)
    __atomic_store_n(&d->gone, 1, __ATOMIC_RELAXED);  // (or a wait that can't be made: nothing will come)
}

// Whether d's other side has gone: a pipe's says so in `gone`, a parent's
// Doorbell on the Signal.
static bool gone(descriptor_t *d) {
  if (!d->pipe && !d->gone) take_bits(d, td_stdio_gone(index_of(d)), TD_POLL);
  return __atomic_load_n(&d->gone, __ATOMIC_ACQUIRE) != 0;
}

// Sleeps for d's bits as its ring says to; false once the other side has gone.
static bool sleep_on(descriptor_t *d) {
  if (__atomic_load_n(&d->gone, __ATOMIC_ACQUIRE)) return false;
  uint32_t k = index_of(d);
  if (croi_ring_prepare_sleep(&d->ring) && !__atomic_load_n(&d->gone, __ATOMIC_ACQUIRE))
    take_bits(d, td_stdio_ring(k) | (d->pipe ? 0 : td_stdio_gone(k)), 0);
  croi_ring_end_sleep(&d->ring);
  return !__atomic_load_n(&d->gone, __ATOMIC_ACQUIRE);
}

static void ring_other(descriptor_t *d, bool wake) {
  if (!wake) return;
  if (!d->pipe) {
    td_ath_doorbell_ring(d->bell);
    return;
  }
  int partner = __atomic_load_n(&d->partner, __ATOMIC_RELAXED);  // its close may be under way
  if (partner >= 0) td_ath_signal_raise(stdio.signal, td_stdio_ring((uint32_t)partner));
}

int32_t td_stdio_put_fd(int32_t fd, const void *bytes, uint64_t n) {
  descriptor_t *d = hold(fd);
  if (!d) return TD_STDIO_NONE;
  int32_t result = d->reads || d->ended ? TD_STDIO_NONE : gone(d) ? TD_STDIO_CLOSED : TD_STDIO_OK;
  uint64_t done = 0;
  while (result == TD_STDIO_OK && done < n) {
    bool wake;
    uint64_t written = croi_ring_write_bytes(&d->ring, (const uint8_t *)bytes + done, n - done, &wake);
    ring_other(d, wake);
    done += written;
    // A reader that broke the ring reads no more: it has gone too.
    if (d->ring.broken || (written == 0 && !sleep_on(d))) result = TD_STDIO_CLOSED;
  }
  td_lock_release(&d->lock);
  return result;
}

bool td_stdio_write_fd(int32_t fd, const void *bytes, uint64_t n) {
  int32_t result = td_stdio_put_fd(fd, bytes, n);
  if (result == TD_STDIO_CLOSED) td_closed_pipe();
  return result == TD_STDIO_OK;
}

int64_t td_stdio_read_fd(int32_t fd, void *buffer, uint64_t n) {
  descriptor_t *d = hold(fd);
  if (!d) return -1;
  int64_t result = -1;
  bool last = false;  // the writer has gone, and what it wrote before is still there
  while (d->reads) {
    bool ended, wake;
    uint64_t got = croi_ring_read_bytes(&d->ring, buffer, n, &ended, &wake);
    ring_other(d, wake);
    result = (int64_t)got;
    if (got || ended || last || d->ring.broken || n == 0) break;
    last = !sleep_on(d);
  }
  td_lock_release(&d->lock);
  return result;
}

// d's end mark, once; its lock held. With `may_wait`, until the ring has room
// for it (a descriptor a parent reads: it drains). Without, a full ring drops it
// and the going of the Doorbell, or the pipe's word, says the end: this never
// blocks, as a pipe's close and the process's exit mustn't (the reader may be
// this process).
static void end_entry(descriptor_t *d, bool may_wait) {
  if (d->reads || d->ended) return;
  for (;;) {
    bool wake = false;
    bool done = !d->ring.broken && croi_ring_write_end(&d->ring, &wake);
    ring_other(d, wake);
    if (done || d->ring.broken || !may_wait || !sleep_on(d)) break;
  }
  d->ended = true;
}

void td_stdio_end_fd(int32_t fd) {
  descriptor_t *d = hold(fd);
  if (!d) return;
  end_entry(d, !d->pipe);
  td_lock_release(&d->lock);
}

void td_stdio_close_fd(int32_t fd) {
  descriptor_t *d = hold(fd);
  if (!d) return;
  end_entry(d, false);
  // Its side goes: a parent's Doorbell, whose end the parent hears of, or
  // a pipe's word; and the ring, a pipe's with the last of its two ends.
  td_lock_acquire(&table_lock);
  bool mapped = !d->pipe || d->partner < 0;
  uint64_t base = d->base, bell = d->bell, other = 0;
  if (d->pipe && d->partner >= 0) {
    descriptor_t *p = &stdio.d[d->partner];
    __atomic_store_n(&p->partner, -1, __ATOMIC_RELAXED);
    __atomic_store_n(&p->gone, 1, __ATOMIC_RELEASE);
    other = td_stdio_ring((uint32_t)d->partner);
  }
  d->bell = 0;
  d->ended = true;
  __atomic_store_n(&d->fd, -1, __ATOMIC_RELEASE);
  td_lock_release(&table_lock);
  td_lock_release(&d->lock);
  if (other) td_ath_signal_raise(stdio.signal, other);
  let_go(bell);
  if (mapped) td_ath_vm_unmap(td_runtime_domain, base, TD_STDIO_RING_SIZE);
}

bool td_stdio_write(const void *bytes, uint64_t n) { return td_stdio_write_fd(1, bytes, n); }

int64_t td_stdio_read(void *buffer, uint64_t n) { return td_stdio_read_fd(0, buffer, n); }

// Every written descriptor's end mark, at exit: none waits for room, or for
// a thread that is still writing (its lock is held while it sleeps on a full
// ring, and taking it would keep the process from ending). The process's end
// lets every Doorbell go, which says the end where no mark does.
void td_stdio_end(void) {
  td_lock_acquire(&table_lock);
  unsigned count = stdio.count;
  td_lock_release(&table_lock);
  for (unsigned i = 0; i < count; i++) {
    descriptor_t *d = &stdio.d[i];
    uint32_t free = 0;
    if (!__atomic_compare_exchange_n(&d->lock, &free, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) continue;
    if (d->fd >= 0) end_entry(d, false);
    td_lock_release(&d->lock);
  }
}
