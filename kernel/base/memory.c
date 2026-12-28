// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/memory.h>
#include <rt/panic.h>

// The tree: four levels of 512, indexed by nine bits of the page number each. An
// interior slot holds the frame of the node below; a leaf slot the frame of the
// page with bit 0 set.
#define LEVELS 4
#define ENTRIES 512
#define PRESENT UINT64_C(1)

static unsigned index_at(uint64_t n, unsigned level)
{
    return n >> (9 * (LEVELS - 1 - level)) & (ENTRIES - 1);
}

static uint32_t charged_frame(struct memory *m, uint64_t *pa)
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

// The leaf slot of page n, making nodes if `make`.
static uint32_t leaf(struct memory *m, uint64_t n, bool make, uint64_t **out)
{
    uint64_t *slot = &m->tree;
    for (unsigned level = 0; level < LEVELS; level++) {
        if (!*slot) {
            if (!make) {
                *out = nullptr;
                return VX_OK;
            }
            uint64_t node;
            uint32_t status = charged_frame(m, &node);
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
    uint32_t status = leaf(m, n, alloc, &slot);
    if (status != VX_OK)
        return status;
    if (slot && *slot & PRESENT) {
        *pa = *slot & ~PRESENT;
        return VX_OK;
    }
    *pa = 0;
    if (!alloc)
        return VX_OK;
    status = charged_frame(m, pa);
    if (status != VX_OK)
        return status;
    clean_if_uncached(m, *pa);
    *slot = *pa | PRESENT;
    return VX_OK;
}

static void release_page(struct memory *m, uint64_t *slot)
{
    uint64_t pa = *slot & ~PRESENT;
    *slot = 0;
    if (m->flags & MEMORY_FIXED)
        return; // neither the frame nor a charge for it is the memory's
    clean_if_uncached(m, pa);
    frame_release(pa);
    account_uncharge(m->object.payer, PAGE_SIZE);
}

// Releases present pages at or past `from` under the node at `frame`, which
// covers pages from `base`, while *step lasts. True if the walk finished.
static bool trim(struct memory *m, uint64_t frame, unsigned level, uint64_t base, uint64_t from,
                 unsigned *step)
{
    uint64_t *e = machine_phys(frame);
    uint64_t span = UINT64_C(1) << (9 * (LEVELS - 1 - level));
    for (unsigned i = 0; i < ENTRIES; i++) {
        uint64_t first = base + i * span;
        if (!e[i] || first + span <= from)
            continue;
        if (level + 1 < LEVELS) {
            if (!trim(m, e[i], level + 1, first, from, step))
                return false;
        } else if (e[i] & PRESENT) {
            if (!*step)
                return false;
            (*step)--;
            release_page(m, &e[i]);
        }
    }
    return true;
}

bool memory_trim(struct memory *m, uint64_t n, unsigned step)
{
    return !m->tree || trim(m, m->tree, 0, 0, n, &step);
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

// One physical run, taken at once.
static uint32_t fill_contiguous(struct memory *m)
{
    unsigned order = 0;
    while (order <= FRAME_ORDER_MAX && (UINT64_C(1) << order) < m->pages)
        order++;
    if (order > FRAME_ORDER_MAX)
        return VX_NO_MEMORY;
    uint64_t *slot;
    LOCKED(&m->lock);
    // The nodes first, so that nothing can fail once the run is taken.
    for (uint64_t n = 0; n < m->pages; n += ENTRIES) {
        uint32_t status = leaf(m, n, true, &slot);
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
        leaf(m, n, false, &slot);
        clean_if_uncached(m, pa);
        *slot = pa | PRESENT;
    }
    return VX_OK;
}

uint32_t memory_new(struct account *payer, uint64_t pages, uint32_t flags, uint64_t max,
                    struct memory **out)
{
    const uint32_t known =
        VX_MEM_EAGER | VX_MEM_EXEC | VX_MEM_RESIZABLE | VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS;
    bool resizable = flags & VX_MEM_RESIZABLE;
    bool device = flags & (VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS);
    if (flags & ~known || (device && flags & (VX_MEM_EXEC | VX_MEM_RESIZABLE)) ||
        (resizable && flags & VX_MEM_EAGER) || (resizable ? pages > max : max != 0 || !pages) ||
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
    m->mappings.next = m->mappings.prev = &m->mappings;
    if (flags & VX_MEM_CONTIGUOUS) {
        status = fill_contiguous(m);
        if (status != VX_OK) {
            object_drop(o);
            return status;
        }
    }
    *out = m;
    return VX_OK;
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
    m->mappings.next = m->mappings.prev = &m->mappings;
    {
        LOCKED(&m->lock);
        for (uint64_t n = 0; n < pages && status == VX_OK; n++) {
            uint64_t *slot;
            status = leaf(m, n, true, &slot);
            if (status == VX_OK)
                *slot = (pa + n * PAGE_SIZE) | PRESENT;
        }
    }
    if (status != VX_OK) {
        object_drop(o);
        return status;
    }
    *out = m;
    return VX_OK;
}

// Nodes go after the pages under them.
static void free_nodes(struct memory *m, uint64_t frame, unsigned level)
{
    if (level + 1 < LEVELS) {
        const uint64_t *e = machine_phys(frame);
        for (unsigned i = 0; i < ENTRIES; i++) {
            if (e[i])
                free_nodes(m, e[i], level + 1);
        }
    }
    frame_free(frame, 0);
    account_uncharge(m->object.payer, PAGE_SIZE);
}

// No mapping is left: each holds a ref.
static enum job_result destroy(struct object *o)
{
    struct memory *m = (struct memory *)o;
    if (!life_dead(&o->life))
        return space_resize_rest(m);
    LOCKED(&m->lock);
    if (!memory_trim(m, 0, 64))
        return JOB_AGAIN;
    if (m->tree)
        free_nodes(m, m->tree, 0);
    m->tree = 0;
    return JOB_DESTROYED;
}

void memory_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct memory), .queue = QUEUE_RECLAIM, .step = destroy};
    object_register(VX_KIND_MEMORY, &ops);
}
