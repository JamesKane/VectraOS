// SPDX-License-Identifier: BSD-2-Clause
// Domains (M01-2 §4.1, §4.2): an account, a handle table and an address space,
// and their end. Threads join with M01-4.
#pragma once
#include <kbase/domstate.h>
#include <kbase/handle.h>
#include <kbase/space.h>

struct domain {
    struct object object;
    mc_u32 state; // DOMSTATE
    uint32_t reap_step;
    struct account *account; // its own; object.payer is the parent's
    struct handle_table handles;
    struct space space;
    struct domain *parent; // held; null for the first
    uint32_t authorities, max_priority;
    _Atomic uint32_t managers; // MANAGE entries in ancestors' tables
    struct lock thread_lock;   // a leaf
    struct list_node threads;
    struct list_node cursor; // where the kill walk is
    bool has_threads, walking;
    _Atomic uint64_t cpu_ns;
    uint64_t id;
    uint32_t cause; // enum vx_cause
    uint64_t end_code;
};

void domain_register(void);
// The support page's frames, mapped read-only in every domain made after this.
void domain_support(const uint64_t *frames, unsigned count);
// Called when the first domain has been reaped.
extern void (*domain_first_ended)(uint32_t cause, uint64_t code);

// The first domain: its account is a root of `budget` bytes.
uint32_t domain_first(uint64_t budget, struct domain **out);
// A child, with one ref for the caller's handle. The caller has checked the
// authorities and priority against its own.
uint32_t domain_new(struct domain *parent, uint32_t authorities, uint32_t max_priority,
                    uint64_t budget, struct domain **out);

void domain_kill(struct domain *d, uint32_t cause, uint64_t code);
bool domain_is_dead(struct domain *d);
