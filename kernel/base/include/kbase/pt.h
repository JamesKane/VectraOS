// SPDX-License-Identifier: BSD-2-Clause
// A user page table in the hardware's format (M01-3 §2.3). The caller holds the
// space's lock. Table frames are charged and freed only with the whole table.
#pragma once
#include <kbase/account.h>
#include <kbase/machine.h>

struct pt {
    uint64_t root;
    struct account *payer;
};

uint32_t pt_init(struct pt *pt, struct account *payer);
// VX_OK, or VX_BUDGET / VX_NO_MEMORY when a table frame is missing.
uint32_t pt_map(struct pt *pt, uint64_t va, uint64_t pa, unsigned access, enum pt_type type);
void pt_unmap(struct pt *pt, uint64_t va);
void pt_protect(struct pt *pt, uint64_t va, unsigned access);
bool pt_walk(const struct pt *pt, uint64_t va, uint64_t *pa, unsigned *access);
// One step of freeing the tables, at most `step` of them. True when all are
// gone. Nothing else may use the table once this has begun.
bool pt_destroy(struct pt *pt, unsigned step);
