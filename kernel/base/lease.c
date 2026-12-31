// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/lease.h>
#include <kbase/machine.h>
#include <kbase/slab.h>
#include <rt/string.h>

// One lock for the tree and every lease's notices: a leaf, under which nothing
// is done but list work and deferred raises.
static struct lock tree = LOCK_INIT(RANK_LEAF);
static struct slab lists = SLAB_INIT(sizeof(struct lease_lists));
static struct slab identities = SLAB_INIT(LEASE_IDENTITY_BYTES);
static struct lease *root; // the kernel's ref keeps it
static uint64_t rsdp_address;
static_assert(sizeof(struct lease_lists) <= PAGE_SIZE && LEASE_IDENTITY_BYTES <= PAGE_SIZE);

void lease_platform(uint64_t rsdp)
{
    rsdp_address = rsdp;
}

uint64_t lease_rsdp(void)
{
    return rsdp_address;
}

uint32_t lease_new(struct account *payer, struct lease **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_LEASE, payer, &o);
    if (status != VX_OK)
        return status;
    struct lease *l = (struct lease *)o;
    leasenode_init(&l->node, 0);
    list_init(&l->held);
    *out = l;
    return VX_OK;
}

static uint32_t room(struct lease *l, struct slab *s, uint32_t size, void **out)
{
    uint32_t status = account_charge(l->object.payer, size);
    if (status != VX_OK)
        return status;
    if (!(*out = slab_alloc(s))) {
        account_uncharge(l->object.payer, size);
        return VX_NO_MEMORY;
    }
    return VX_OK;
}

uint32_t lease_room(struct lease *l)
{
    uint32_t status = VX_OK;
    if (l->mmio_count || l->port_count || l->line_count)
        status = room(l, &lists, sizeof *l->lists, (void **)&l->lists);
    if (status == VX_OK && l->identity_count)
        status = room(l, &identities, LEASE_IDENTITY_BYTES, (void **)&l->identity);
    return status;
}

static bool range_within(const struct vx_range *r, const struct lease *p)
{
    if (!r->length || r->base + r->length < r->base)
        return false;
    for (uint32_t i = 0; !p->all && i < p->mmio_count; i++) {
        const struct vx_range *in = &p->lists->mmio[i];
        if (r->base >= in->base && r->base + r->length <= in->base + in->length)
            return true;
    }
    return p->all;
}

static bool ports_within(const struct vx_ports *r, const struct lease *p)
{
    uint32_t end = (uint32_t)r->base + r->count;
    if (!r->count || r->reserved || end > 0x10000)
        return false;
    for (uint32_t i = 0; !p->all && i < p->port_count; i++) {
        const struct vx_ports *in = &p->lists->ports[i];
        if (r->base >= in->base && end <= (uint32_t)in->base + in->count)
            return true;
    }
    return p->all;
}

static bool line_within(uint32_t line, const struct lease *p)
{
    for (uint32_t i = 0; !p->all && i < p->line_count; i++)
        if (p->lists->lines[i] == line)
            return true;
    return p->all;
}

static bool identity_within(const struct vx_dma_identity *d, const struct lease *p)
{
    // A requester is its number; the others are their names.
    if (d->type < 1 || d->type > 3 || (d->type != 1 && (d->requester || !d->name[0])) ||
        (d->type == 1 && (d->requester > UINT32_C(0xFFFFFF) || d->name[0])) ||
        d->name[sizeof d->name - 1])
        return false;
    // Zero after the name: one spelling for one device.
    bool ended = false;
    for (size_t i = 0; i < sizeof d->name; i++) {
        if (ended && d->name[i])
            return false;
        ended = ended || !d->name[i];
    }
    for (uint32_t i = 0; !p->all && i < p->identity_count; i++)
        if (memcmp(&p->identity[i], d, sizeof *d) == 0)
            return true;
    return p->all;
}

// The parent's lists never change once it is linked, so they are read unlocked.
static bool subset(const struct lease *p, const struct lease *c)
{
    bool ok = !(c->traps & ~p->traps) && !(c->flags & ~p->flags);
    for (uint32_t i = 0; ok && i < c->mmio_count; i++)
        ok = range_within(&c->lists->mmio[i], p);
    for (uint32_t i = 0; ok && i < c->port_count; i++)
        ok = ports_within(&c->lists->ports[i], p);
    for (uint32_t i = 0; ok && i < c->line_count; i++)
        ok = line_within(c->lists->lines[i], p);
    for (uint32_t i = 0; ok && i < c->identity_count; i++)
        ok = identity_within(&c->identity[i], p);
    return ok;
}

uint32_t lease_link(struct lease *parent, struct lease *child, uint32_t vectors)
{
    if (!subset(parent, child))
        return VX_INVALID;
    LOCKED(&tree);
    return leasenode_derive(&parent->node, &child->node, vectors);
}

uint32_t lease_root(struct account *payer, struct lease **out)
{
    lock_acquire(&tree);
    struct lease *l = root;
    lock_release(&tree);
    if (!l) {
        uint32_t status = lease_new(payer, &l); // its one ref is the kernel's
        if (status != VX_OK)
            return status;
        l->all = true;
        l->traps = UINT32_MAX;
        l->flags = VX_LEASE_PRESSURE | VX_LEASE_TRACE;
        leasenode_init(&l->node, 252); // the machine's line vectors and messages
        lock_acquire(&tree);
        bool won = !root;
        if (won)
            root = l;
        lock_release(&tree);
        if (!won) {
            object_drop(&l->object);
            l = root;
        }
    }
    if (!object_hold(&l->object))
        return VX_REVOKED;
    *out = l;
    return VX_OK;
}

// Under the tree lock.
static void fire(struct bindings *t)
{
    for (unsigned i = 0; t && i < VX_BINDINGS_MAX; i++)
        if (t->slot[i].bits)
            binding_fire(&t->slot[i]);
}

// The leases whose children are still to hear of a quiesce, and the job that
// tells them, one a step, so that it finishes whoever asked.
static struct list_node telling = {&telling, &telling};
static struct work_node tell_job;
static bool tell_queued;

static enum job_result tell(struct work_node *)
{
    LOCKED(&tree);
    struct leasenode *told;
    if (!leasenode_tell(&telling, &told)) {
        tell_queued = false;
        return JOB_PARKED;
    }
    if (told)
        fire(CONTAINER_OF(told, struct lease, node)->quiesce);
    return JOB_AGAIN;
}

// Under the tree lock: l has just begun to quiesce.
static void quiesce(struct lease *l)
{
    fire(l->quiesce);
    leasenode_queue(&telling, &l->node);
    if (!tell_queued) {
        tell_queued = true;
        tell_job.step = tell;
        work_queue(&tell_job, QUEUE_NOTIFY);
    }
}

// Under the tree lock: one step, and the notices of what it cleared.
static bool sever(struct lease *l)
{
    struct leasenode *cleared;
    enum lease_step step = leasenode_sever(&l->node, &cleared);
    if (step == LEASE_STEP_HELD) {
        // Its windows and lines end; each leaves when it has been taken apart.
        struct lease *d = CONTAINER_OF(cleared, struct lease, node);
        for (struct list_node *n = d->held.next; n != &d->held; n = n->next)
            object_end(CONTAINER_OF(n, struct holding, sibling)->object);
    } else if (cleared) {
        fire(CONTAINER_OF(cleared, struct lease, node)->clear);
    }
    return step == LEASE_STEP_MORE || step == LEASE_STEP_HELD;
}

bool lease_holds_range(const struct lease *l, uint64_t base, uint64_t length)
{
    struct vx_range r = {base, length};
    return range_within(&r, l);
}

bool lease_holds_ports(const struct lease *l, uint16_t base, uint32_t count)
{
    struct vx_ports r = {.base = base, .count = (uint16_t)count};
    if (count > UINT16_MAX) // every port: more than one entry can name
        return l->all;
    return ports_within(&r, l);
}

bool lease_holds_identity(const struct lease *l, const struct vx_dma_identity *d)
{
    return identity_within(d, l);
}

bool lease_is_root(const struct lease *l)
{
    return l == root;
}

bool lease_holds_line(const struct lease *l, uint32_t number)
{
    return line_within(number, l);
}

uint32_t lease_take_vectors(struct lease *l, uint32_t n)
{
    LOCKED(&tree);
    if (n > l->node.vectors)
        return VX_LIMIT;
    l->node.vectors -= n;
    return VX_OK;
}

void lease_give_vectors(struct lease *l, uint32_t n)
{
    LOCKED(&tree);
    l->node.vectors += n;
}

bool lease_live(struct lease *l)
{
    LOCKED(&tree);
    return leasenode_live(&l->node);
}

uint32_t lease_attach(struct lease *l, struct holding *h, struct object *o)
{
    LOCKED(&tree);
    if (!leasenode_live(&l->node))
        return VX_REVOKED;
    l->node.holds++;
    h->object = o;
    h->lease = l;
    list_insert_before(&l->held, &h->sibling);
    return VX_OK;
}

void lease_detach(struct holding *h)
{
    LOCKED(&tree);
    if (!h->lease)
        return;
    list_remove(&h->sibling);
    h->lease->node.holds--;
    h->lease = nullptr;
}

struct lease *lease_of_holding(struct holding *h)
{
    LOCKED(&tree);
    // A lease with something linked has not been destroyed, but its refs may be gone.
    return h->lease && object_hold(&h->lease->object) ? h->lease : nullptr;
}

bool lease_sever_step(struct lease *l)
{
    LOCKED(&tree);
    return sever(l);
}

uint32_t lease_end_step(struct lease *l, bool gone, bool *first, bool *more)
{
    LOCKED(&tree);
    *first = *more = false;
    if (l->node.state == LEASE_HELD && !gone) {
        l->node.state = LEASE_QUIESCING;
        quiesce(l);
        *first = true;
        return VX_BUSY;
    }
    *more = sever(l);
    return VX_OK;
}

uint32_t lease_done(struct lease *l)
{
    LOCKED(&tree);
    if (l->node.state == LEASE_HELD)
        return VX_INVALID;
    if (l->node.state == LEASE_QUIESCING)
        l->node.state = LEASE_SEVERING;
    return VX_OK;
}

uint32_t lease_state_of(struct lease *l)
{
    LOCKED(&tree);
    return l->node.state == LEASE_HELD ? 0 : l->node.state == LEASE_CLEAR ? 2 : 1;
}

static uint32_t table(struct bindings **slot, struct account *payer)
{
    lock_acquire(&tree);
    bool have = *slot;
    lock_release(&tree);
    if (have)
        return VX_OK;
    uint32_t status = account_charge(payer, sizeof **slot);
    if (status != VX_OK)
        return status;
    struct bindings *t = bindings_alloc();
    if (!t) {
        account_uncharge(payer, sizeof *t);
        return VX_NO_MEMORY;
    }
    bindings_init(t, &tree, payer);
    lock_acquire(&tree);
    bool won = !*slot;
    if (won)
        *slot = t;
    lock_release(&tree);
    if (!won)
        bindings_free(t);
    return VX_OK;
}

// Under the tree lock: the signals bound, one kind or both.
static unsigned bound(const struct lease *l)
{
    unsigned n = 0;
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++)
        n += l->quiesce->slot[i].bits != 0;
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++) {
        const struct binding *c = &l->clear->slot[i];
        bool seen = false;
        for (unsigned j = 0; c->bits && j < VX_BINDINGS_MAX; j++) {
            const struct binding *q = &l->quiesce->slot[j];
            seen = seen || (q->bits && q->signal.index == c->signal.index &&
                            q->signal.generation == c->signal.generation);
        }
        n += c->bits && !seen;
    }
    return n;
}

uint32_t lease_notify(struct lease *l, struct weak signal, uint64_t quiesce, uint64_t clear,
                      struct account *payer)
{
    uint32_t status = table(&l->quiesce, payer);
    if (status == VX_OK)
        status = table(&l->clear, payer);
    if (status != VX_OK)
        return status;
    LOCKED(&tree);
    // Off first, so that the count is of the others, and ended signals go too.
    struct binding *q, *c;
    (void)bindings_set(l->quiesce, signal, 0, &q);
    (void)bindings_set(l->clear, signal, 0, &c);
    if (!quiesce && !clear)
        return VX_OK;
    if (bound(l) >= VX_BINDINGS_MAX)
        return VX_LIMIT;
    (void)bindings_set(l->quiesce, signal, quiesce, &q);
    (void)bindings_set(l->clear, signal, clear, &c);
    // A lease already there raises at once.
    if (q && l->node.state != LEASE_HELD)
        binding_fire(q);
    if (c && l->node.state == LEASE_CLEAR)
        binding_fire(c);
    return VX_OK;
}

// No handle is left: what hangs from it is severed, and it leaves its parent.
static enum job_result destroy_lease(struct object *o)
{
    struct lease *l = (struct lease *)o;
    struct bindings *q = nullptr, *c = nullptr;
    {
        LOCKED(&tree);
        if (sever(l))
            return JOB_AGAIN;
        if (l->quiesce && bindings_release(l->quiesce))
            q = l->quiesce;
        if (l->clear && bindings_release(l->clear))
            c = l->clear;
    }
    if (q)
        bindings_free(q);
    if (c)
        bindings_free(c);
    if (l->lists) {
        slab_free(&lists, l->lists);
        account_uncharge(o->payer, sizeof *l->lists);
    }
    if (l->identity) {
        slab_free(&identities, l->identity);
        account_uncharge(o->payer, LEASE_IDENTITY_BYTES);
    }
    return JOB_DESTROYED;
}

static const struct kind_ops leases = {
    .size = sizeof(struct lease), .queue = QUEUE_RECLAIM, .step = destroy_lease};

void lease_register(void)
{
    object_register(VX_KIND_LEASE, &leases);
}

void lease_reset(void)
{
    slab_reset(&lists);
    slab_reset(&identities);
    root = nullptr;
    list_init(&telling);
    tell_queued = false;
}
