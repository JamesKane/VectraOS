// SPDX-License-Identifier: BSD-2-Clause
// Budgets in bytes, a tree that follows the domains (M01-2 §2.4). A child's
// limit is charged to its parent when it is made, so what a subtree can take is
// bounded by its root.
#pragma once
#include <stdint.h>

struct account;

// The first account, with no parent.
struct account *account_root(uint64_t limit);
// VX_OK, VX_BUDGET past the parent's limit, VX_LIMIT past the nesting limit, or
// VX_NO_MEMORY.
uint32_t account_child(struct account *parent, uint64_t limit, struct account **out);

uint32_t account_charge(struct account *a, uint64_t bytes);
void account_uncharge(struct account *a, uint64_t bytes);

// Its domain has been reaped: the unused part goes back up. The record goes
// when nothing is charged to it and it has no children.
void account_end(struct account *a);

uint64_t account_used(const struct account *a);
uint64_t account_limit(const struct account *a);
// Records alive (tests).
unsigned account_count(void);
void account_reset(void);
