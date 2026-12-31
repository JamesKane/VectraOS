// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/binding.h>
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/lock.h>
#include <kbase/slab.h>
#include <rt/panic.h>

struct account {
    struct account *parent;
    uint64_t limit, used;
    uint32_t children, depth;
    bool dead;
    // Its domain still exists and may be asked to charge it: a dead record is
    // refused, a freed one would be somebody else's.
    bool kept;
    struct bindings *pressure; // made by the first pressure_bind
};

static struct lock lock = LOCK_INIT(RANK_LEAF);
static struct slab slab = SLAB_INIT(sizeof(struct account));
static unsigned count;

struct account *account_root(uint64_t limit)
{
    struct account *a = slab_alloc(&slab);
    if (!a)
        return nullptr;
    a->limit = limit;
    a->depth = 0;
    a->kept = true;
    LOCKED(&lock);
    count++;
    return a;
}

// Under the lock, after `used` rose from `before`: the bindings whose threshold
// the free part fell under are owed a raise.
static void pressed(struct account *a, uint64_t before)
{
    if (!a->pressure)
        return;
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++) {
        struct binding *b = &a->pressure->slot[i];
        if (b->bits && a->limit - before >= b->low && a->limit - a->used < b->low)
            binding_fire(b);
    }
}

static struct bindings machine; // machine-wide, under the lock
static bool watched;

// Under the lock, before `bytes` more are taken: each binding whose threshold
// the machine's free memory falls under is owed a raise, once until it has
// been above it again.
static void machine_pressed(uint64_t bytes)
{
    if (!watched)
        return;
    uint64_t free = frame_free_count() * PAGE_SIZE;
    free = free > bytes ? free - bytes : 0;
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++) {
        struct binding *b = &machine.slot[i];
        bool low = b->bits && free < b->low;
        if (low && !b->below)
            binding_fire(b);
        b->below = low;
    }
}

uint32_t pressure_machine_bind(struct weak signal, uint64_t bits, uint64_t low_pages)
{
    LOCKED(&lock);
    if (!watched && !bits)
        return VX_OK;
    if (!watched)
        bindings_init(&machine, &lock, nullptr);
    watched = true;
    struct binding *b;
    uint32_t status = bindings_set(&machine, signal, bits, &b);
    if (b) {
        b->low = low_pages > UINT64_MAX / PAGE_SIZE ? UINT64_MAX : low_pages * PAGE_SIZE;
        b->below = false;
        machine_pressed(0);
    }
    return status;
}

uint32_t account_child(struct account *parent, uint64_t limit, struct account **out)
{
    if (parent->depth >= VX_DOMAIN_DEPTH_MAX - 1)
        return VX_LIMIT;
    struct account *a = slab_alloc(&slab);
    if (!a)
        return VX_NO_MEMORY;
    uint32_t status = VX_OK;
    {
        LOCKED(&lock);
        if (parent->dead || limit > parent->limit - parent->used) {
            status = VX_BUDGET;
        } else {
            parent->used += limit;
            pressed(parent, parent->used - limit);
            parent->children++;
            *a = (struct account){
                .parent = parent, .limit = limit, .depth = parent->depth + 1, .kept = true};
            count++;
        }
    }
    if (status != VX_OK)
        slab_free(&slab, a);
    else
        *out = a;
    return status;
}

uint32_t account_charge(struct account *a, uint64_t bytes)
{
    LOCKED(&lock);
    if (a->dead || bytes > a->limit - a->used)
        return VX_BUDGET;
    a->used += bytes;
    pressed(a, a->used - bytes);
    machine_pressed(bytes);
    return VX_OK;
}

// Under the lock. Frees the records that have nothing left, returning them in
// out so that they are released after it.
static unsigned settle(struct account *a, struct account *out[VX_DOMAIN_DEPTH_MAX])
{
    unsigned n = 0;
    while (a && a->dead && !a->used && !a->children && !a->kept) {
        struct account *parent = a->parent;
        if (parent)
            parent->children--;
        out[n++] = a;
        count--;
        a = parent;
    }
    return n;
}

// Under the lock: lowers a, and its dead ancestors with it.
static void lower(struct account *a, uint64_t bytes)
{
    while (a) {
        if (bytes > a->used)
            panic("account: uncharged more than was charged");
        a->used -= bytes;
        if (!a->dead)
            break;
        a->limit -= bytes;
        a = a->parent;
    }
}

void account_uncharge(struct account *a, uint64_t bytes)
{
    struct account *gone[VX_DOMAIN_DEPTH_MAX];
    unsigned n;
    {
        LOCKED(&lock);
        lower(a, bytes);
        n = settle(a, gone);
    }
    for (unsigned i = 0; i < n; i++)
        slab_free(&slab, gone[i]);
}

void account_end(struct account *a)
{
    struct account *gone[VX_DOMAIN_DEPTH_MAX];
    unsigned n;
    struct bindings *pressure;
    bool last = false;
    {
        LOCKED(&lock);
        // Its table is charged to it, so the record lasts until that goes.
        pressure = a->pressure;
        a->pressure = nullptr;
        if (pressure)
            last = bindings_release(pressure);
        uint64_t unused = a->limit - a->used;
        a->limit = a->used;
        a->dead = true;
        lower(a->parent, unused);
        n = settle(a, gone);
    }
    for (unsigned i = 0; i < n; i++)
        slab_free(&slab, gone[i]);
    if (last)
        bindings_free(pressure);
}

void account_release(struct account *a)
{
    struct account *gone[VX_DOMAIN_DEPTH_MAX];
    unsigned n;
    {
        LOCKED(&lock);
        a->kept = false;
        n = settle(a, gone);
    }
    for (unsigned i = 0; i < n; i++)
        slab_free(&slab, gone[i]);
}

uint32_t account_pressure_bind(struct account *a, struct weak signal, uint64_t bits,
                               uint64_t low_pages)
{
    // Made with no lock held: a charge and a frame.
    struct bindings *table = nullptr;
    uint32_t short_of = VX_OK;
    bool none;
    {
        LOCKED(&lock);
        none = !a->pressure;
    }
    if (none && bits) {
        short_of = account_charge(a, sizeof *table);
        if (short_of == VX_OK && !(table = bindings_alloc())) {
            account_uncharge(a, sizeof *table);
            short_of = VX_NO_MEMORY;
        }
        if (table)
            bindings_init(table, &lock, a);
    }
    uint32_t status = VX_OK;
    {
        LOCKED(&lock);
        if (a->dead) {
            status = VX_REVOKED;
        } else if (!a->pressure && bits) {
            if (table) {
                a->pressure = table;
                table = nullptr;
            } else {
                status = short_of;
            }
        }
        if (status == VX_OK && a->pressure) {
            struct binding *b;
            status = bindings_set(a->pressure, signal, bits, &b);
            if (b) {
                b->low = low_pages > UINT64_MAX / PAGE_SIZE ? UINT64_MAX : low_pages * PAGE_SIZE;
                if (a->limit - a->used < b->low)
                    binding_fire(b); // short already
            }
        }
    }
    if (table)
        bindings_free(table);
    return status;
}

uint64_t account_used(const struct account *a)
{
    return a->used;
}

uint64_t account_limit(const struct account *a)
{
    return a->limit;
}

unsigned account_count(void)
{
    return count;
}

void account_reset(void)
{
    slab_reset(&slab);
    bindings_reset();
    count = 0;
    watched = false;
}
