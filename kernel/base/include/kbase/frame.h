// SPDX-License-Identifier: BSD-2-Clause
// Physical memory: one record per page and a buddy allocator over them
// (M01-3 §2.1). A frame is zeroed when it is allocated. A pinned frame is not
// freed: its release marks it orphaned and the last unpin frees it.
#pragma once
#include <handoff/bootinfo.h>
#include <stdatomic.h>
#include <stdint.h>

#define FRAME_ORDER_MAX 10

enum frame_state : uint8_t {
    FRAME_RESERVED, // not ours to give out
    FRAME_FREE,
    FRAME_USED,
    FRAME_CACHED, // on a core's list
};

struct frame {
    uint32_t next, prev; // on a free list, by frame index
    enum frame_state state;
    uint8_t order;
    _Atomic uint8_t published; // made visible to instruction fetch (M01-3 §4.2)
    uint8_t spare;
    _Atomic uint32_t pins; // pins:31, orphaned:1
};
static_assert(sizeof(struct frame) <= 24);

// Takes the free ranges of the sorted memory map. Returns false if there are
// more separate runs than it can track or none is usable.
bool frame_init(const struct memory_range *ranges, uint32_t count);

// The physical address of 2^order zeroed frames, or 0.
uint64_t frame_alloc(unsigned order);
void frame_free(uint64_t pa, unsigned order);
// `pages` zeroed single frames in one physical run, of any length, freed one by
// one; 0 if no run is long enough. Past 2^FRAME_ORDER_MAX the run is made of
// adjacent blocks of that order.
uint64_t frame_alloc_run(uint64_t pages);
// Makes an allocation of 2^order into single frames, freed one by one.
void frame_split(uint64_t pa, unsigned order);

// The record of an allocated frame.
struct frame *frame_of(uint64_t pa);
void frame_pin(uint64_t pa);
void frame_unpin(uint64_t pa);
// Its owner is done with a single frame: freed now, or at the last unpin.
void frame_release(uint64_t pa);

// Frames that could be allocated now, and frames under management.
uint64_t frame_free_count(void);
uint64_t frame_total(void);
