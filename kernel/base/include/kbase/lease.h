// SPDX-License-Identifier: BSD-2-Clause
// Leases (kernel §3.7, §4.4): a set of hardware resources, narrowed by derive
// and taken back by end. Windows, lines and streams hang from them.
#pragma once
#include <kbase/binding.h>
#include <kbase/leasetree.h>
#include <kbase/object.h>

#define LEASE_IDENTITY_BYTES (VX_LEASE_LIST_MAX * sizeof(struct vx_dma_identity))

// The lists but the identities, which have a frame of their own.
struct lease_lists {
    struct vx_range mmio[VX_LEASE_LIST_MAX];
    struct vx_ports ports[VX_LEASE_LIST_MAX];
    uint32_t lines[VX_LEASE_LIST_MAX];
};

struct lease {
    struct object object;
    struct leasenode node; // under the lease lock, as all below
    bool all;              // the root: everything
    uint32_t mmio_count, port_count, line_count, identity_count;
    uint32_t traps, flags;
    struct lease_lists *lists;        // null with all three lists empty
    struct vx_dma_identity *identity; // null with none
    struct list_node held;            // struct holding: its windows and lines
    struct bindings *quiesce, *clear; // made at the first lease_notify
};

void lease_register(void);
// What lease_root answers beside the handle.
void lease_platform(uint64_t rsdp);
uint64_t lease_rsdp(void);

// A ref on the one root lease, making it the first time.
uint32_t lease_root(struct account *payer, struct lease **out);
// An empty child to be: lists are filled in by the caller, then linked.
uint32_t lease_new(struct account *payer, struct lease **out);
// Room for the lists the counts ask for. VX_NO_MEMORY or VX_BUDGET.
uint32_t lease_room(struct lease *l);
// VX_OK if every list is well formed and within the parent's, VX_INVALID if not;
// then links it, or VX_REVOKED or VX_LIMIT.
uint32_t lease_link(struct lease *parent, struct lease *child, uint32_t vectors);

// lease_end. VX_BUSY when this began the quiesce. Otherwise a step of the
// severing: VX_OK with *more while there is more to do.
uint32_t lease_end_step(struct lease *l, bool gone, bool *first, bool *more);
// A step of severing only, after lease_end_step began it.
bool lease_sever_step(struct lease *l);
uint32_t lease_done(struct lease *l);     // VX_INVALID while held
uint32_t lease_state_of(struct lease *l); // 0 held, 1 quiescing, 2 clear
// VX_OK, VX_LIMIT, VX_BUDGET or VX_NO_MEMORY. Both zero unbinds.
uint32_t lease_notify(struct lease *l, struct weak signal, uint64_t quiesce, uint64_t clear,
                      struct account *payer);
// ---- what hangs from a lease ----

// A window's or a line's place under its lease.
struct holding {
    struct object *object;    // ended when the lease is severed
    struct lease *lease;      // while linked, under the lease lock
    struct list_node sibling; // in the lease's held, under the lease lock
};

// False once it is quiescing or ended: nothing new is made under it.
bool lease_live(struct lease *l);

bool lease_holds_range(const struct lease *l, uint64_t base, uint64_t length);
bool lease_holds_identity(const struct lease *l, const struct vx_dma_identity *d);
// The one object lease_root answers.
bool lease_is_root(const struct lease *l);
bool lease_holds_ports(const struct lease *l, uint16_t base, uint32_t count);
bool lease_holds_line(const struct lease *l, uint32_t number);
// Message vectors out of the lease's budget, and back. VX_OK or VX_LIMIT.
uint32_t lease_take_vectors(struct lease *l, uint32_t n);
void lease_give_vectors(struct lease *l, uint32_t n);
// VX_REVOKED unless it and all above are held.
uint32_t lease_attach(struct lease *l, struct holding *h, struct object *o);
// Once it is taken apart: the lease no longer waits for it. Nothing for one
// never attached.
void lease_detach(struct holding *h);
// The holding's lease, held for the caller, or null.
struct lease *lease_of_holding(struct holding *h);
void lease_reset(void); // tests
