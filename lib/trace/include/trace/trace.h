// SPDX-License-Identifier: BSD-2-Clause
// A program's trace region (system §13): a header, a table of strings, and a
// ring for each thread that traces. No locks: one writer a ring. A region is
// readable and writable by the traced program, so a reader trusts none of it.
#pragma once
#include <ring/ring.h>
#include <stdatomic.h>
#include <stddef.h>
#include <trace/record.h>

#define TRACE_MAGIC 0x72746474 // "tdtr"
#define TRACE_VERSION 2
#define TRACE_RINGS_MAX 1024

enum trace_category : uint32_t {
    TRACE_APP = 1u << 0,
    TRACE_FRAME = 1u << 1,
    TRACE_AUDIO = 1u << 2,
    TRACE_INPUT = 1u << 3,
    TRACE_IPC = 1u << 4,
    TRACE_IO = 1u << 5,
    TRACE_MARKS = 1u << 6,
};

// At the start of a region; 4096 bytes are kept for it.
struct trace_header {
    uint32_t magic, version;
    uint64_t counter_hz, start, pid;
    uint32_t ring_count, ring_size; // bytes from one ring to the next
    uint64_t strings_off, strings_size;
    _Atomic uint64_t strings_used;
    uint64_t rings_off;
    _Atomic uint32_t rings_claimed; // threads attached now
    uint32_t flags;
    _Atomic uint32_t categories; // the mask, read again at each point
    _Atomic uint32_t refused;    // threads that found no ring
    uint32_t slot_count;
};

// Before each ring's shared-memory ring.
struct trace_ring {
    uint64_t counter_hz, session;
    _Atomic uint64_t dropped;
    uint64_t first_drop, last_drop;
    uint32_t mode, cpu; // cpu: all ones, a thread's
    uint32_t magic, tid;
    _Atomic uint64_t owner; // the thread's whole id; 0: the ring is free
    uint8_t reserved[64];
};
static_assert(sizeof(struct trace_ring) == 128);

// A program's own view of its region: the geometry, kept out of it.
struct trace_region {
    uint8_t *base;
    uint32_t ring_count, ring_size, slot_count;
    uint64_t strings_off, strings_size, rings_off, counter_hz;
};

// One thread's.
struct trace_thread {
    struct trace_region *region; // null: no ring, and every point does nothing
    struct ring ring;
    uint32_t index, tid;
};

// The bytes a region of `rings` rings of `slots` records (a power of two) and
// `strings` bytes of names takes; 0 if the numbers make none.
size_t trace_region_bytes(uint32_t rings, uint32_t slots, size_t strings);
// Lays a region out in zeroed memory, every category off.
bool trace_region_create(struct trace_region *r, void *base, size_t size, uint32_t rings,
                         uint32_t slots, size_t strings, uint64_t counter_hz, uint64_t pid);
// Takes up a region made by another, checking its geometry against `size`.
bool trace_region_open(struct trace_region *r, void *base, size_t size);
void trace_region_categories(struct trace_region *r, uint32_t categories);

// A free ring for the thread `id` (not 0). False: none, which the region counts.
bool trace_thread_begin(struct trace_thread *t, struct trace_region *r, uint64_t id);
// Gives the ring back; its records stay until another thread writes over them.
void trace_thread_end(struct trace_thread *t);

// A name's id for this region, or 0 if the table is full. Callers keep it.
uint32_t trace_intern(struct trace_region *r, const char *name, size_t length);
// The name of an id, copied out; its length, or 0.
size_t trace_name(const struct trace_region *r, uint32_t id, char *out, size_t max);

void trace_put(struct trace_thread *t, uint64_t time, uint16_t kind, uint64_t a, uint64_t b);

static inline bool trace_on(const struct trace_thread *t, uint32_t category)
{
    return t->region &&
           atomic_load_explicit(&((struct trace_header *)(void *)t->region->base)->categories,
                                memory_order_relaxed) &
               category;
}

// Up to 16 bytes of label.
void trace_mark(struct trace_thread *t, const char *label);
static inline void trace_zone(struct trace_thread *t, uint32_t category, uint32_t name,
                              uint64_t from)
{
    if (trace_on(t, category))
        trace_put(t, from, TRACE_ZONE, trace_ticks(), name);
}
static inline void trace_flow(struct trace_thread *t, uint32_t category, uint32_t name, uint64_t id)
{
    if (trace_on(t, category))
        trace_put(t, trace_ticks(), TRACE_FLOW, id, name);
}
static inline void trace_counter(struct trace_thread *t, uint32_t category, uint32_t name,
                                 int64_t value)
{
    if (trace_on(t, category))
        trace_put(t, trace_ticks(), TRACE_COUNTER, name, (uint64_t)value);
}

// Ring `index`, for a reader; false if its header is damaged.
bool trace_ring_read(const struct trace_region *r, uint32_t index, struct ring_reader *rd);
