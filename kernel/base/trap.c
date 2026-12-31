// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/trap.h>

static enum job_result destroy_trap(struct object *o)
{
    struct trap *t = (struct trap *)o;
    atomic_store(&t->ended, true);
    lease_detach(&t->held);
    return JOB_DESTROYED;
}

// As windows: ahead of the lease's destructor, which waits for it.
static const struct kind_ops traps = {
    .size = sizeof(struct trap), .queue = QUEUE_NOTIFY, .step = destroy_trap};

void trap_register(void)
{
    object_register(VX_KIND_TRAP, &traps);
}

uint32_t trap_new(struct account *payer, struct lease *l, uint64_t mask, struct trap **out)
{
    if (!mask || mask >> 32)
        return VX_INVALID;
    if (mask & ~(uint64_t)l->traps)
        return VX_NO_RIGHTS;
    struct object *o;
    uint32_t status = object_new(VX_KIND_TRAP, payer, &o);
    if (status != VX_OK)
        return status;
    struct trap *t = (struct trap *)o;
    t->mask = (uint32_t)mask;
    status = lease_attach(l, &t->held, o);
    if (status != VX_OK) {
        object_drop(o);
        return status;
    }
    *out = t;
    return VX_OK;
}
