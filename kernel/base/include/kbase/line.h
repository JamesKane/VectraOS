// SPDX-License-Identifier: BSD-2-Clause
// Lines (kernel §3.7): interrupts a lease gives, one wired one or up to 32
// message vectors of a requester. A shared wired line signals every holder. A
// level one is masked from arrival until every holder has acknowledged; an edge
// one is never masked once armed, as not every controller keeps an edge that
// arrives while it is. Message vectors are never masked.
#pragma once
#include <kbase/lease.h>
#include <kbase/source.h>
#include <stdatomic.h>

#define LINE_NUMBERS 1020
#define LINE_VECTORS 32

struct line {
    struct object object;
    struct lock lock;         // rank 50
    struct watchers watchers; // under the lock
    uint64_t pending;         // unacknowledged vector bits, under the lock
    struct holding held;      // under its lease
    struct list_node sharing; // in the wire's holders, under the lines lock
    uint32_t number;          // the wire, or the requester
    bool message;
    uint32_t count;              // vectors
    uint8_t slot[LINE_VECTORS];  // each one's message number
    uint32_t core[LINE_VECTORS]; // and core, under the lines lock
    struct lease *budget;        // whose the vectors are
    uint32_t taken;              // and how many of its budget they took
    bool attached;               // on its wire, under the lines lock
    bool owes;                   // the wire stays masked for it, under the lines lock
    _Atomic bool detached;       // off its wire for good
};

void line_register(void);
// VX_OK, VX_INVALID (number or flags), VX_NO_RIGHTS (outside the lease),
// VX_BUSY (held, and not shared alike), VX_LIMIT, VX_REVOKED, VX_BUDGET or
// VX_NO_MEMORY.
uint32_t line_new(struct account *payer, struct lease *l, uint32_t number, uint32_t flags,
                  struct line **out);
// count vectors of the requester, out[i] what to write into the device for
// vector i. VX_OK, VX_INVALID, VX_NO_RIGHTS, VX_UNSUPPORTED, VX_LIMIT (the
// lease's budget or the machine's numbers), VX_REVOKED, VX_BUDGET or
// VX_NO_MEMORY.
uint32_t line_new_message(struct account *payer, struct lease *l, uint32_t requester, bool msix,
                          uint32_t count, struct vx_vector *out, struct line **line);
// VX_INVALID for bits outside the line's vectors.
uint32_t line_ack(struct line *n, uint64_t bits);
void line_info(struct line *n, struct vx_line_info *out);
// VX_INVALID (vector or core), VX_BUSY (amd64: a level interrupt in service) or
// VX_REVOKED.
uint32_t line_steer(struct line *n, uint32_t vector, uint32_t core, struct vx_vector *out);
// The controller took the interrupt; from the arch, with interrupts off.
void line_arrived(uint32_t number);
// From the arch, as line_arrived.
void line_message_arrived(uint32_t slot);
void line_reset(void); // tests
