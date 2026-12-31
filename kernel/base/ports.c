// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/ports.h>
#include <rt/string.h>

struct grant {
    struct object object;
    struct holding held;     // under its lease
    struct weak domain;      // who has the ports
    struct list_node listed; // in the space's grants, under its lock
    uint32_t base, count;
    bool linked; // under the space's lock: the list's ref is the lister's
};

static _Atomic uint64_t generations = 1;

static uint8_t *byte_of(const struct ioports *io, uint32_t port)
{
    return (uint8_t *)machine_phys(io->page[port / 8 / PAGE_SIZE]) + port / 8 % PAGE_SIZE;
}

// Under the space's lock.
static bool denied_all(const struct ioports *io, uint32_t base, uint32_t count)
{
    for (uint32_t p = base; p < base + count; p++)
        if (!(*byte_of(io, p) & 1u << p % 8))
            return false;
    return true;
}

// Under the space's lock.
static void permit(struct ioports *io, uint32_t base, uint32_t count, bool allowed)
{
    for (uint32_t p = base; p < base + count; p++) {
        if (allowed)
            *byte_of(io, p) &= (uint8_t)~(1u << p % 8);
        else
            *byte_of(io, p) |= (uint8_t)(1u << p % 8);
    }
    atomic_store_explicit(&io->generation, atomic_fetch_add(&generations, 1), memory_order_release);
}

// Under the space's lock: the bitmap, made at the first grant and charged to
// the domain.
static uint32_t bitmap(struct domain *d)
{
    struct space *s = &d->space;
    if (s->io)
        return VX_OK;
    uint32_t status = account_charge(d->account, PAGE_SIZE + PORTS_BYTES);
    if (status != VX_OK)
        return status;
    uint64_t at = frame_alloc(0); // the record; the bits are two more
    if (!at) {
        account_uncharge(d->account, PAGE_SIZE + PORTS_BYTES);
        return VX_NO_MEMORY;
    }
    struct ioports *io = machine_phys(at);
    uint64_t bits = frame_alloc(1);
    if (!bits) {
        frame_free(at, 0);
        account_uncharge(d->account, PAGE_SIZE + PORTS_BYTES);
        return VX_NO_MEMORY;
    }
    io->page[0] = bits;
    io->page[1] = bits + PAGE_SIZE;
    memset(machine_phys(io->page[0]), 0xff, PAGE_SIZE);
    memset(machine_phys(io->page[1]), 0xff, PAGE_SIZE);
    s->io = io;
    return VX_OK;
}

uint32_t ports_grant(struct account *payer, struct lease *l, struct domain *d, uint64_t base,
                     uint64_t count)
{
    if (!machine_has_ports())
        return VX_UNSUPPORTED;
    if (!count || base > 0xffff || count > 0x10000 - base)
        return VX_INVALID;
    if (!lease_holds_ports(l, (uint16_t)base, (uint32_t)count) ||
        machine_ports_kernel((uint32_t)base, (uint32_t)count))
        return VX_NO_RIGHTS;
    struct object *o;
    uint32_t status = object_new(KIND_PORTS, payer, &o);
    if (status != VX_OK)
        return status;
    struct grant *g = (struct grant *)o; // its one ref is to be the list's
    g->domain = object_weak(&d->object);
    g->base = (uint32_t)base;
    g->count = (uint32_t)count;
    // Under the lease first: a severed lease gives no port.
    status = lease_attach(l, &g->held, o);
    if (status == VX_OK) {
        struct space *s = &d->space;
        LOCKED(&s->lock);
        // Ended already, its destructor may have run and found nothing.
        if (s->closed || life_dead(&o->life))
            status = VX_REVOKED;
        if (status == VX_OK)
            status = bitmap(d);
        if (status == VX_OK && !denied_all(s->io, g->base, g->count))
            status = VX_BUSY;
        if (status == VX_OK) {
            permit(s->io, g->base, g->count, true);
            list_insert_before(&s->port_grants, &g->listed);
            g->linked = true;
        }
    }
    if (status != VX_OK) {
        object_drop(o); // its destructor detaches
        return status;
    }
    machine_flush_all_cores();
    return VX_OK;
}

void ports_close(struct domain *d)
{
    struct space *s = &d->space;
    for (;;) {
        struct grant *g;
        {
            LOCKED(&s->lock);
            if (list_empty(&s->port_grants))
                break;
            g = CONTAINER_OF(s->port_grants.next, struct grant, listed);
            list_remove(&g->listed);
            g->linked = false;
        }
        object_end(&g->object);
        object_drop(&g->object);
    }
    struct ioports *io;
    {
        LOCKED(&s->lock);
        io = s->io;
        s->io = nullptr;
    }
    if (!io)
        return;
    frame_free(io->page[0], 1);
    frame_free(machine_pa(io), 0);
    account_uncharge(d->account, PAGE_SIZE + PORTS_BYTES);
}

// Its ports are taken back on every core, then the lease hears.
static enum job_result destroy_grant(struct object *o)
{
    struct grant *g = (struct grant *)o;
    struct domain *d = (struct domain *)object_pin(g->domain);
    bool mine = false;
    if (d) {
        struct space *s = &d->space;
        LOCKED(&s->lock);
        if (g->linked) {
            list_remove(&g->listed);
            g->linked = false;
            mine = true;
            if (s->io)
                permit(s->io, g->base, g->count, false);
        }
    }
    if (mine) {
        machine_flush_all_cores();
        object_drop(o); // the list's
    }
    if (d)
        object_unpin(&d->object);
    lease_detach(&g->held);
    return JOB_DESTROYED;
}

void ports_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct grant), .queue = QUEUE_NOTIFY, .step = destroy_grant};
    object_register(KIND_PORTS, &ops);
}
