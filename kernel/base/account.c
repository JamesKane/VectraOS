// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/lock.h>
#include <kbase/slab.h>
#include <rt/panic.h>

struct account {
    struct account *parent;
    uint64_t limit, used;
    uint32_t children, depth;
    bool dead;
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
    LOCKED(&lock);
    count++;
    return a;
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
            parent->children++;
            *a = (struct account){.parent = parent, .limit = limit, .depth = parent->depth + 1};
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
    return VX_OK;
}

// Under the lock. Frees the records that have nothing left, returning them in
// out so that they are released after it.
static unsigned settle(struct account *a, struct account *out[VX_DOMAIN_DEPTH_MAX])
{
    unsigned n = 0;
    while (a && a->dead && !a->used && !a->children) {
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
    {
        LOCKED(&lock);
        uint64_t unused = a->limit - a->used;
        a->limit = a->used;
        a->dead = true;
        lower(a->parent, unused);
        n = settle(a, gone);
    }
    for (unsigned i = 0; i < n; i++)
        slab_free(&slab, gone[i]);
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
    count = 0;
}
