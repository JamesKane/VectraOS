// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/line.h>
#include <kbase/machine.h>
#include <kbase/sched.h>
#include <rt/string.h>

// The wires and who holds them, and the controller's registers. Arrivals take
// it, then each holder's lock.
static struct lock lines = LOCK_INIT(RANK_LINES);

static struct wire {
    struct list_node holders; // set up with the first
    uint32_t count, flags, core;
} wires[LINE_NUMBERS];

static unsigned next_core; // new wires and vectors go round the cores

// Whose each message number is, under the lines lock.
static struct {
    struct line *line;
    uint8_t vector;
} messages[MSI_SLOTS];

// Under the lines lock: unmasked unless a holder still owes an acknowledgement.
static void settle(const struct wire *w)
{
    bool owed = false;
    for (const struct list_node *n = w->holders.next; n != &w->holders; n = n->next)
        owed = owed || CONTAINER_OF(n, struct line, sharing)->owes;
    machine_line_mask((uint32_t)(w - wires), owed);
}

// Under the lines lock.
static uint32_t join(struct line *n, uint32_t flags)
{
    struct wire *w = &wires[n->number];
    // The lease may have been severed already, and the destructor run: it takes
    // this lock after the line is marked dead, so one of the two sees the other.
    if (life_dead(&n->object.life))
        return VX_REVOKED;
    if (w->count) {
        if (!(flags & VX_LINE_SHARED) || w->flags != flags)
            return VX_BUSY;
        // It asked nothing of the device yet: it owes nothing.
    } else {
        unsigned core = next_core++ % sched_cores();
        uint32_t status = machine_line_open(n->number, flags, core);
        if (status != VX_OK)
            return status;
        list_init(&w->holders);
        w->flags = flags;
        w->core = core;
        // Masked when taken: its first holder arms it.
        n->owes = true;
    }
    list_insert_before(&w->holders, &n->sharing);
    w->count++;
    n->attached = true;
    return VX_OK;
}

uint32_t line_new(struct account *payer, struct lease *l, uint32_t number, uint32_t flags,
                  struct line **out)
{
    if (flags & ~(VX_LINE_LEVEL | VX_LINE_ACTIVE_LOW | VX_LINE_SHARED) || number >= LINE_NUMBERS ||
        !machine_line_valid(number))
        return VX_INVALID;
    if (!lease_holds_line(l, number))
        return VX_NO_RIGHTS;
    struct object *o;
    uint32_t status = object_new(VX_KIND_LINE, payer, &o);
    if (status != VX_OK)
        return status;
    struct line *n = (struct line *)o;
    n->lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    watchers_init(&n->watchers);
    n->number = number;
    n->count = 1;
    // Under the lease first: a severed lease takes no line from the machine.
    status = lease_attach(l, &n->held, o);
    if (status == VX_OK) {
        LOCKED(&lines);
        status = join(n, flags);
    }
    if (status != VX_OK) {
        object_drop(o); // its destructor detaches
        return status;
    }
    *out = n;
    return VX_OK;
}

void line_arrived(uint32_t number)
{
    if (number >= LINE_NUMBERS)
        return;
    LOCKED(&lines);
    struct wire *w = &wires[number];
    bool level = w->flags & VX_LINE_LEVEL;
    if (!w->count) {
        machine_line_mask(number, true);
        return;
    }
    if (level)
        machine_line_mask(number, true);
    for (struct list_node *at = w->holders.next; at != &w->holders; at = at->next) {
        struct line *n = CONTAINER_OF(at, struct line, sharing);
        // An edge arrival may have been taken before the wire was opened anew:
        // it leaves a first holder's arming owed.
        n->owes = n->owes || level;
        LOCKED(&n->lock);
        n->pending |= 1;
        source_changed(&n->object);
    }
}

// Under the lines lock: one vector of n more.
static uint32_t add_vector(struct line *n, struct vx_vector *out)
{
    uint32_t slot = 0, slots = machine_msi_slots();
    while (slot < slots && messages[slot].line)
        slot++;
    if (slot >= slots)
        return VX_LIMIT;
    unsigned core = next_core++ % sched_cores();
    // Known before it can arrive.
    messages[slot].line = n;
    messages[slot].vector = (uint8_t)n->count;
    uint32_t status = machine_msi_open(n->number, slot, core, out);
    if (status != VX_OK) {
        messages[slot].line = nullptr;
        return status;
    }
    n->slot[n->count] = (uint8_t)slot;
    n->core[n->count] = core;
    n->count++;
    return VX_OK;
}

uint32_t line_new_message(struct account *payer, struct lease *l, uint32_t requester, bool msix,
                          uint32_t count, struct vx_vector *out, struct line **line)
{
    if (!count || count > (msix ? LINE_VECTORS : 1) || requester > UINT32_C(0xffffff))
        return VX_INVALID;
    struct vx_dma_identity id = {.type = 1, .requester = requester};
    if (!lease_holds_identity(l, &id))
        return VX_NO_RIGHTS;
    if (!machine_msi_slots())
        return VX_UNSUPPORTED;
    struct object *o;
    uint32_t status = object_new(VX_KIND_LINE, payer, &o);
    if (status != VX_OK)
        return status;
    struct line *n = (struct line *)o;
    n->lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    watchers_init(&n->watchers);
    n->number = requester;
    n->message = true;
    status = lease_attach(l, &n->held, o);
    if (status == VX_OK)
        status = lease_take_vectors(l, count);
    if (status == VX_OK) {
        LOCKED(&lines);
        n->budget = l; // held until the destructor has given them back
        n->taken = count;
        // As join: a severed lease's line may have been taken apart already.
        status = life_dead(&n->object.life) ? VX_REVOKED : VX_OK;
        while (status == VX_OK && n->count < count)
            status = add_vector(n, &out[n->count]);
        n->attached = status == VX_OK;
    }
    if (status != VX_OK) {
        object_drop(o); // its destructor gives back what it took
        return status;
    }
    *line = n;
    return VX_OK;
}

void line_message_arrived(uint32_t slot)
{
    if (slot >= MSI_SLOTS)
        return;
    LOCKED(&lines);
    struct line *n = messages[slot].line;
    if (!n)
        return;
    LOCKED(&n->lock);
    n->pending |= UINT64_C(1) << messages[slot].vector;
    source_changed(&n->object);
}

uint32_t line_ack(struct line *n, uint64_t bits)
{
    if (bits >> n->count)
        return VX_INVALID;
    if (!bits)
        return VX_OK;
    LOCKED(&lines);
    {
        LOCKED(&n->lock);
        n->pending &= ~bits;
        source_changed(&n->object);
    }
    if (n->attached && n->owes) {
        n->owes = false;
        settle(&wires[n->number]);
    }
    return VX_OK;
}

void line_info(struct line *n, struct vx_line_info *out)
{
    memset(out, 0, sizeof *out);
    out->kind = n->message ? 2 : 1;
    out->count = n->count;
    out->number_or_flags = n->number;
    LOCKED(&lines);
    if (n->message)
        memcpy(out->core, n->core, n->count * sizeof n->core[0]);
    else
        out->core[0] = wires[n->number].core;
}

uint32_t line_steer(struct line *n, uint32_t vector, uint32_t core, struct vx_vector *out)
{
    if (vector >= n->count || core >= sched_cores())
        return VX_INVALID;
    LOCKED(&lines);
    if (!n->attached)
        return VX_REVOKED;
    if (n->message) {
        uint32_t moved = machine_msi_move(n->slot[vector], core, out);
        if (moved == VX_OK)
            n->core[vector] = core;
        return moved;
    }
    uint32_t status = machine_line_steer(n->number, core);
    if (status != VX_OK)
        return status;
    wires[n->number].core = core;
    *out = (struct vx_vector){.core = core};
    return VX_OK;
}

// A holder that ends has acknowledged.
static enum job_result destroy_line(struct object *o)
{
    struct line *n = (struct line *)o;
    {
        LOCKED(&lines);
        if (n->budget) {
            // What it took, whether or not it was ever complete.
            uint32_t took = n->taken;
            for (uint32_t i = 0; i < n->count; i++) {
                machine_msi_close(n->slot[i]);
                messages[n->slot[i]].line = nullptr;
            }
            lease_give_vectors(n->budget, took);
            n->budget = nullptr;
            n->attached = false;
        } else if (n->attached) {
            struct wire *w = &wires[n->number];
            list_remove(&n->sharing);
            n->attached = false;
            if (--w->count)
                settle(w);
            else
                machine_line_close(n->number);
        }
    }
    source_end(o);
    atomic_store(&n->detached, true);
    lease_detach(&n->held);
    return JOB_DESTROYED;
}

// As a window: ahead of the lease's destructor, which waits for it.
static const struct kind_ops line_ops = {
    .size = sizeof(struct line), .queue = QUEUE_NOTIFY, .step = destroy_line};

static struct lock *source_lock(struct object *o)
{
    return &((struct line *)o)->lock;
}

static struct watchers *source_watchers(struct object *o)
{
    return &((struct line *)o)->watchers;
}

static uint64_t source_level(struct object *o, uint64_t mask, uint64_t)
{
    return ((struct line *)o)->pending & mask;
}

static const struct source_ops line_source = {
    .lock = source_lock, .watchers = source_watchers, .level = source_level};

void line_register(void)
{
    object_register(VX_KIND_LINE, &line_ops);
    source_register(VX_KIND_LINE, &line_source);
}

void line_reset(void)
{
    memset(wires, 0, sizeof wires);
    memset(messages, 0, sizeof messages);
    next_core = 0;
}
