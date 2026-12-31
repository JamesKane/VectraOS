// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/memory.h>
#include <kbase/pager.h>
#include <rt/panic.h>

// The tree: four levels of 512, indexed by nine bits of the page number each. An
// interior slot holds the frame of the node below; a leaf slot the frame of the
// page with bit 0 set.
#define LEVELS 4
#define ENTRIES 512

static unsigned index_at(uint64_t n, unsigned level)
{
    return n >> (9 * (LEVELS - 1 - level)) & (ENTRIES - 1);
}

uint32_t memory_frame(struct memory *m, uint64_t *pa)
{
    uint32_t status = account_charge(m->object.payer, PAGE_SIZE);
    if (status != VX_OK)
        return status;
    *pa = frame_alloc(0);
    if (!*pa) {
        account_uncharge(m->object.payer, PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    return VX_OK;
}

uint32_t memory_slot(struct memory *m, uint64_t n, bool make, uint64_t **out)
{
    uint64_t *slot = &m->tree;
    for (unsigned level = 0; level < LEVELS; level++) {
        if (!*slot) {
            if (!make) {
                *out = nullptr;
                return VX_OK;
            }
            uint64_t node;
            uint32_t status = memory_frame(m, &node);
            if (status != VX_OK)
                return status;
            *slot = node;
        }
        slot = (uint64_t *)machine_phys(*slot) + index_at(n, level);
    }
    *out = slot;
    return VX_OK;
}

static void clean_if_uncached(const struct memory *m, uint64_t pa)
{
    if (m->flags & VX_MEM_UNCACHED)
        machine_cache_flush(pa);
}

uint32_t memory_page(struct memory *m, uint64_t n, bool alloc, uint64_t *pa)
{
    uint64_t *slot;
    if (m->flags & MEMORY_WINDOW) {
        *pa = n < m->pages ? m->base + n * PAGE_SIZE : 0;
        return VX_OK;
    }
    alloc = alloc && !(m->flags & VX_MEM_PAGED);
    uint32_t status = memory_slot(m, n, alloc, &slot);
    if (status != VX_OK)
        return status;
    if (slot && *slot & SLOT_PRESENT) {
        *pa = *slot & SLOT_FRAME;
        return VX_OK;
    }
    *pa = 0;
    if (!alloc)
        return VX_OK;
    status = memory_frame(m, pa);
    if (status != VX_OK)
        return status;
    clean_if_uncached(m, *pa);
    *slot = *pa | SLOT_PRESENT;
    return VX_OK;
}

void memory_release_page(struct memory *m, uint64_t *slot)
{
    uint64_t pa = *slot & SLOT_FRAME;
    *slot = 0;
    if (m->flags & MEMORY_FIXED)
        return; // neither the frame nor a charge for it is the memory's
    clean_if_uncached(m, pa);
    frame_release(pa);
    account_uncharge(m->object.payer, PAGE_SIZE);
}

// Entries one step of a trim looks at, empty ones and whole missing subtrees
// included.
#define TRIM_LOOKS 2048

static uint64_t span_of(unsigned level) // pages under one entry of a node
{
    return UINT64_C(1) << (9 * (LEVELS - 1 - level));
}

static void release_slot(struct memory *m, uint64_t *slot)
{
    if (*slot == SLOT_FAILED)
        *slot = 0;
    else if (*slot & SLOT_PRESENT)
        memory_release_page(m, slot);
    else if (*slot & SLOT_REQUEST)
        pager_cut(m, slot);
}

bool memory_trim(struct memory *m, uint64_t *at, unsigned step, bool prune)
{
    for (unsigned looks = TRIM_LOOKS; m->tree && *at < MEMORY_PAGES_MAX; looks--) {
        if (!looks)
            return false;
        // Down to page *at, or to the first entry on the way that is empty.
        uint64_t *slot[LEVELS + 1] = {&m->tree};
        unsigned level = 0;
        for (;;) {
            slot[level + 1] = (uint64_t *)machine_phys(*slot[level]) + index_at(*at, level);
            if (!*slot[level + 1] || level + 1 == LEVELS)
                break;
            level++;
        }
        uint64_t *entry = slot[level + 1];
        if (*entry) { // a leaf entry with something in it
            if (!step)
                return false;
            step--;
            release_slot(m, entry);
        } else {
            // The empty entries after it, without coming down again for each.
            while (looks > 1 && index_at(*at, level) + 1 < ENTRIES && !entry[1]) {
                entry++;
                *at += span_of(level);
                looks--;
            }
        }
        *at = (*at | (span_of(level) - 1)) + 1;
        if (!prune)
            continue;
        // The walk has left these nodes, so everything under them is gone.
        for (unsigned n = level + 1; n-- > 0 && !(*at & (span_of(n) * ENTRIES - 1));) {
            frame_free(*slot[n], 0);
            account_uncharge(m->object.payer, PAGE_SIZE);
            *slot[n] = 0;
        }
    }
    return true;
}

uint32_t memory_fill(struct memory *m, uint64_t *next, unsigned step, bool *done)
{
    LOCKED(&m->lock);
    while (step && *next < m->pages) {
        uint64_t pa;
        uint32_t status = memory_page(m, *next, true, &pa);
        if (status != VX_OK)
            return status;
        (*next)++;
        step--;
    }
    *done = *next >= m->pages;
    return VX_OK;
}

// One physical run, taken at once, of 2^order frames at least, which is also
// its alignment.
static uint32_t fill_contiguous(struct memory *m, unsigned order)
{
    while (order <= FRAME_ORDER_MAX && (UINT64_C(1) << order) < m->pages)
        order++;
    if (order > FRAME_ORDER_MAX)
        return VX_NO_MEMORY;
    uint64_t *slot;
    LOCKED(&m->lock);
    // The nodes first, so that nothing can fail once the run is taken.
    for (uint64_t n = 0; n < m->pages; n += ENTRIES) {
        uint32_t status = memory_slot(m, n, true, &slot);
        if (status != VX_OK)
            return status;
    }
    uint32_t status = account_charge(m->object.payer, m->pages * PAGE_SIZE);
    if (status != VX_OK)
        return status;
    uint64_t run = frame_alloc(order);
    if (!run) {
        account_uncharge(m->object.payer, m->pages * PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    frame_split(run, order);
    for (uint64_t n = 0; n < UINT64_C(1) << order; n++) {
        uint64_t pa = run + n * PAGE_SIZE;
        if (n >= m->pages) {
            frame_free(pa, 0);
            continue;
        }
        memory_slot(m, n, false, &slot);
        clean_if_uncached(m, pa);
        *slot = pa | SLOT_PRESENT;
    }
    return VX_OK;
}

static uint32_t make(struct account *payer, uint64_t pages, uint32_t flags, uint64_t max,
                     unsigned order, struct memory **out)
{
    const uint32_t known = VX_MEM_EAGER | VX_MEM_EXEC | VX_MEM_RESIZABLE | VX_MEM_PAGED |
                           VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS;
    bool resizable = flags & VX_MEM_RESIZABLE;
    bool device = flags & (VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS);
    if (flags & ~known || (device && flags & (VX_MEM_EXEC | VX_MEM_RESIZABLE)) ||
        (resizable && flags & VX_MEM_EAGER) ||
        (flags & VX_MEM_PAGED && flags & (VX_MEM_EAGER | VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS)) ||
        (resizable ? pages > max : max != 0 || !pages) ||
        (resizable ? max : pages) > MEMORY_PAGES_MAX || (resizable && !max))
        return VX_INVALID;
    struct object *o;
    uint32_t status = object_new(VX_KIND_MEMORY, payer, &o);
    if (status != VX_OK)
        return status;
    struct memory *m = (struct memory *)o;
    m->lock.rank = RANK_MEMORY;
    m->flags = device ? flags | VX_MEM_EAGER : flags;
    m->pages = m->trim_from = pages;
    m->max_pages = resizable ? max : pages;
    pager_init(m);
    if (flags & VX_MEM_CONTIGUOUS) {
        status = fill_contiguous(m, order);
        if (status != VX_OK) {
            object_drop(o);
            return status;
        }
    }
    *out = m;
    return VX_OK;
}

uint32_t memory_new(struct account *payer, uint64_t pages, uint32_t flags, uint64_t max,
                    struct memory **out)
{
    return make(payer, pages, flags, max, 0, out);
}

uint32_t memory_contiguous(struct account *payer, uint64_t pages, uint32_t flags, unsigned order,
                           struct memory **out)
{
    return make(payer, pages, flags | VX_MEM_CONTIGUOUS, 0, order, out);
}

uint32_t memory_fixed(struct account *payer, uint64_t pa, uint64_t pages, struct memory **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_MEMORY, payer, &o);
    if (status != VX_OK)
        return status;
    struct memory *m = (struct memory *)o;
    m->lock.rank = RANK_MEMORY;
    m->flags = VX_MEM_EAGER | MEMORY_FIXED;
    m->pages = m->trim_from = m->max_pages = pages;
    pager_init(m);
    {
        LOCKED(&m->lock);
        for (uint64_t n = 0; n < pages && status == VX_OK; n++) {
            uint64_t *slot;
            status = memory_slot(m, n, true, &slot);
            if (status == VX_OK)
                *slot = (pa + n * PAGE_SIZE) | SLOT_PRESENT;
        }
    }
    if (status != VX_OK) {
        object_drop(o);
        return status;
    }
    *out = m;
    return VX_OK;
}

uint32_t memory_runs(struct account *payer, const uint64_t *pa, unsigned n, uint64_t each,
                     struct memory **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_MEMORY, payer, &o);
    if (status != VX_OK)
        return status;
    struct memory *m = (struct memory *)o;
    m->lock.rank = RANK_MEMORY;
    m->flags = VX_MEM_EAGER | MEMORY_FIXED;
    m->pages = m->trim_from = m->max_pages = n * each;
    pager_init(m);
    {
        LOCKED(&m->lock);
        for (uint64_t page = 0; page < m->pages && status == VX_OK; page++) {
            uint64_t *slot;
            status = memory_slot(m, page, true, &slot);
            if (status == VX_OK)
                *slot = (pa[page / each] + page % each * PAGE_SIZE) | SLOT_PRESENT;
        }
    }
    if (status != VX_OK) {
        object_drop(o);
        return status;
    }
    *out = m;
    return VX_OK;
}

uint32_t memory_window(struct account *payer, uint64_t pa, uint64_t pages, uint32_t type,
                       struct memory **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_MEMORY, payer, &o);
    if (status != VX_OK)
        return status;
    struct memory *m = (struct memory *)o;
    m->lock.rank = RANK_MEMORY;
    m->flags = MEMORY_FIXED | MEMORY_WINDOW | type;
    m->pages = m->trim_from = m->max_pages = pages;
    m->base = pa;
    pager_init(m);
    *out = m;
    return VX_OK;
}

// No mapping is left: each holds a ref.
static enum job_result destroy(struct object *o)
{
    struct memory *m = (struct memory *)o;
    if (!life_dead(&o->life))
        return space_resize_rest(m);
    bool more;
    {
        LOCKED(&m->lock);
        // Whoever still waits had a mapping that has gone: it runs again.
        pager_wake_all(m);
        more = !memory_trim(m, &m->reap, 64, true);
        more = pager_waking(m) || more;
    }
    pager_reap(m);
    return more ? JOB_AGAIN : JOB_DESTROYED;
}

void memory_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct memory), .queue = QUEUE_RECLAIM, .step = destroy};
    object_register(VX_KIND_MEMORY, &ops);
}
