// SPDX-License-Identifier: BSD-2-Clause
// A Trap (kernel §3.7): the firmware and machine functions a lease gives, those
// of its mask and no other. It ends with its lease.
#pragma once
#include <kbase/lease.h>
#include <stdatomic.h>

struct trap {
    struct object object;
    struct holding held; // under its lease
    uint32_t mask;       // bit (1 << function)
    _Atomic bool ended;  // off its lease
};

void trap_register(void);
// VX_OK, VX_INVALID (no function named), VX_NO_RIGHTS (one outside the lease's),
// VX_REVOKED, VX_LIMIT, VX_BUDGET or VX_NO_MEMORY.
uint32_t trap_new(struct account *payer, struct lease *l, uint64_t mask, struct trap **out);
