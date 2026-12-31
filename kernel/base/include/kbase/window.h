// SPDX-License-Identifier: BSD-2-Clause
// Windows (kernel §3.7): a range of device addresses a lease gives, mapped
// through a memory of fixed pages. Ended by destroy, its last handle or its
// lease's severing, and gone from every space before that is over.
#pragma once
#include <handoff/bootinfo.h>
#include <kbase/list.h>
#include <kbase/memory.h>
#include <stdatomic.h>

#define WINDOWS_MAX 512

struct lease;

struct window {
    struct object object;
    struct memory *memory;    // held until the walk is over
    struct lease *lease;      // while linked, under the lease lock
    struct list_node sibling; // in the lease's windows, under the lease lock
    uint64_t base, end;       // fixed for the object's life
    uint32_t type, slot;      // slot: in the table of live ranges
    struct walk walk;         // the destructor's
    bool shut;                // the memory has no pages
    _Atomic bool unmapped;    // no space has an entry of it
};

void window_register(void);
// What no window may cover: every range of the memory map but MMIO, the
// framebuffer excepted, and each range then forbidden.
void window_platform(const struct memory_range *ranges, uint32_t count, uint64_t framebuffer,
                     uint64_t framebuffer_size);
void window_forbid(uint64_t base, uint64_t length); // at boot only

// VX_OK, VX_INVALID (not page aligned, empty, a forbidden range, a bad type),
// VX_NO_RIGHTS (outside the lease), VX_BUSY (overlaps a window of another
// type), VX_LIMIT, VX_REVOKED, VX_BUDGET or VX_NO_MEMORY.
uint32_t window_new(struct account *payer, struct lease *l, uint64_t base, uint64_t length,
                    uint32_t type, struct window **out);
// Part of parent, of its type and under its lease.
uint32_t window_divide(struct account *payer, struct window *parent, uint64_t base, uint64_t length,
                       uint32_t type, struct window **out);
// The memory the window maps through, held for the caller, or null once the
// window is gone.
struct memory *window_memory(struct window *w);
void window_reset(void); // tests
