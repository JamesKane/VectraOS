// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/lock.h>
#include <kbase/machine.h>
#include <rt/panic.h>
#include <rt/string.h>

#define REGIONS 64 // kept memory cuts free runs
#define CACHE 64
#define NONE UINT32_MAX
#define ORPHANED (1u << 31)

// A run of physical memory and the records of its pages, which live at its
// start. Frame indices count across regions.
struct region {
    uint64_t base;         // page number
    uint32_t first, count; // indices
    struct frame *frame;
};

static struct region region[REGIONS];
static unsigned regions;
static uint32_t free_list[FRAME_ORDER_MAX + 1];
static struct lock lock = LOCK_INIT(RANK_LEAF);
static _Atomic uint64_t free_count, total;

// Each core's single frames. Only its own core touches a cache: the kernel is
// not preempted.
static struct {
    uint32_t index[CACHE];
    unsigned n;
} cache[VX_CORES_MAX];

static struct frame *at(uint32_t index)
{
    unsigned r = 0;
    while (index >= region[r].first + region[r].count)
        r++;
    return &region[r].frame[index - region[r].first];
}

static uint64_t page_of(uint32_t index)
{
    unsigned r = 0;
    while (index >= region[r].first + region[r].count)
        r++;
    return region[r].base + (index - region[r].first);
}

static uint32_t index_of(uint64_t pa)
{
    uint64_t page = pa / PAGE_SIZE;
    for (unsigned r = 0; r < regions; r++) {
        if (page >= region[r].base && page - region[r].base < region[r].count)
            return region[r].first + (uint32_t)(page - region[r].base);
    }
    panic("frame: %llx is not memory", (unsigned long long)pa);
}

struct frame *frame_of(uint64_t pa)
{
    return at(index_of(pa));
}

static void push(unsigned order, uint32_t index)
{
    struct frame *f = at(index);
    f->state = FRAME_FREE;
    f->order = (uint8_t)order;
    f->prev = NONE;
    f->next = free_list[order];
    if (f->next != NONE)
        at(f->next)->prev = index;
    free_list[order] = index;
}

static void unlink(unsigned order, uint32_t index)
{
    struct frame *f = at(index);
    if (f->prev != NONE)
        at(f->prev)->next = f->next;
    else
        free_list[order] = f->next;
    if (f->next != NONE)
        at(f->next)->prev = f->prev;
}

// Under the lock. Merges with the buddy while it is free and whole.
static void give(uint32_t index, unsigned order)
{
    unsigned r = 0;
    while (index >= region[r].first + region[r].count)
        r++;
    uint64_t page = region[r].base + (index - region[r].first);
    at(index)->state = FRAME_RESERVED; // until pushed, or merged into one
    while (order < FRAME_ORDER_MAX) {
        uint64_t other = page ^ (UINT64_C(1) << order);
        if (other < region[r].base ||
            other + (UINT64_C(1) << order) > region[r].base + region[r].count)
            break;
        uint32_t j = region[r].first + (uint32_t)(other - region[r].base);
        struct frame *b = at(j);
        if (b->state != FRAME_FREE || b->order != order)
            break;
        unlink(order, j);
        b->state = FRAME_RESERVED;
        if (other < page) {
            page = other;
            index = j;
        }
        order++;
    }
    push(order, index);
}

// Under the lock.
static uint32_t take(unsigned order)
{
    unsigned have = order;
    while (have <= FRAME_ORDER_MAX && free_list[have] == NONE)
        have++;
    if (have > FRAME_ORDER_MAX)
        return NONE;
    uint32_t index = free_list[have];
    unlink(have, index);
    while (have > order) {
        have--;
        push(have, index + (1u << have));
    }
    return index;
}

bool frame_init(const struct memory_range *ranges, uint32_t count)
{
    regions = 0;
    for (unsigned i = 0; i <= FRAME_ORDER_MAX; i++)
        free_list[i] = NONE;
    memset(cache, 0, sizeof cache);
    uint32_t first = 0;
    uint64_t usable = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (ranges[i].kind != MEMORY_FREE)
            continue;
        uint64_t base = (ranges[i].base + PAGE_SIZE - 1) / PAGE_SIZE;
        uint64_t end = (ranges[i].base + ranges[i].size) / PAGE_SIZE;
        if (base == 0)
            base = 1; // address 0 means "none"
        if (end <= base)
            continue;
        uint64_t pages = end - base;
        uint64_t records = (pages * sizeof(struct frame) + PAGE_SIZE - 1) / PAGE_SIZE;
        if (pages <= records + 1)
            continue;
        if (regions == REGIONS || pages > UINT32_MAX - first - 1)
            return false;
        struct region *r = &region[regions++];
        r->frame = machine_phys(base * PAGE_SIZE);
        r->base = base + records;
        r->first = first;
        r->count = (uint32_t)(pages - records);
        memset(r->frame, 0, r->count * sizeof(struct frame));
        first += r->count;
        usable += r->count;
    }
    atomic_store(&total, usable);
    atomic_store(&free_count, usable);
    LOCKED(&lock);
    for (unsigned r = 0; r < regions; r++) {
        uint64_t page = region[r].base, left = region[r].count;
        uint32_t index = region[r].first;
        while (left) {
            unsigned order = FRAME_ORDER_MAX;
            while ((page & ((UINT64_C(1) << order) - 1)) || (UINT64_C(1) << order) > left)
                order--;
            push(order, index);
            page += UINT64_C(1) << order;
            index += 1u << order;
            left -= UINT64_C(1) << order;
        }
    }
    return usable != 0;
}

static uint64_t taken(uint32_t index, unsigned order)
{
    struct frame *f = at(index);
    f->state = FRAME_USED;
    f->order = (uint8_t)order;
    atomic_store_explicit(&f->published, 0, memory_order_relaxed);
    atomic_store_explicit(&f->pins, 0, memory_order_relaxed);
    atomic_fetch_sub(&free_count, UINT64_C(1) << order);
    uint64_t pa = page_of(index) * PAGE_SIZE;
    memset(machine_phys(pa), 0, (size_t)PAGE_SIZE << order);
    return pa;
}

uint64_t frame_alloc(unsigned order)
{
    if (order > FRAME_ORDER_MAX)
        return 0;
    unsigned core = machine_core();
    if (order == 0) {
        if (!cache[core].n) {
            LOCKED(&lock);
            while (cache[core].n < CACHE / 2) {
                uint32_t index = take(0);
                if (index == NONE)
                    break;
                at(index)->state = FRAME_CACHED;
                cache[core].index[cache[core].n++] = index;
            }
        }
        if (!cache[core].n)
            return 0;
        return taken(cache[core].index[--cache[core].n], 0);
    }
    uint32_t index;
    {
        LOCKED(&lock);
        index = take(order);
        if (index != NONE)
            at(index)->state = FRAME_USED;
    }
    return index == NONE ? 0 : taken(index, order);
}

// Under the lock: the first of `blocks` adjacent free blocks of the highest
// order, or NONE.
static uint32_t find_blocks(uint64_t blocks)
{
    const uint64_t each = UINT64_C(1) << FRAME_ORDER_MAX;
    for (unsigned r = 0; r < regions; r++) {
        uint64_t first = (region[r].base + each - 1) & ~(each - 1);
        uint64_t end = region[r].base + region[r].count, have = 0;
        for (uint64_t page = first; page + each <= end; page += each) {
            const struct frame *f = &region[r].frame[page - region[r].base];
            have = f->state == FRAME_FREE && f->order == FRAME_ORDER_MAX ? have + 1 : 0;
            if (have == blocks)
                return region[r].first + (uint32_t)(page - (have - 1) * each - region[r].base);
        }
    }
    return NONE;
}

uint64_t frame_alloc_run(uint64_t pages)
{
    const uint64_t each = UINT64_C(1) << FRAME_ORDER_MAX;
    if (!pages || pages > atomic_load(&total))
        return 0;
    uint64_t pa, got;
    if (pages <= each) {
        unsigned order = 0;
        while ((UINT64_C(1) << order) < pages)
            order++;
        pa = frame_alloc(order);
        if (!pa)
            return 0;
        frame_split(pa, order);
        got = UINT64_C(1) << order;
    } else {
        uint64_t blocks = (pages + each - 1) / each;
        uint32_t index;
        {
            LOCKED(&lock);
            index = find_blocks(blocks);
            if (index == NONE)
                return 0;
            for (uint64_t i = 0; i < blocks; i++) {
                unlink(FRAME_ORDER_MAX, index + (uint32_t)(i * each));
                at(index + (uint32_t)(i * each))->state = FRAME_USED;
            }
        }
        for (uint64_t i = 0; i < blocks; i++)
            (void)taken(index + (uint32_t)(i * each), FRAME_ORDER_MAX);
        pa = page_of(index) * PAGE_SIZE;
        got = blocks * each;
        for (uint64_t i = 0; i < blocks; i++)
            frame_split(pa + i * each * PAGE_SIZE, FRAME_ORDER_MAX);
    }
    for (uint64_t i = pages; i < got; i++)
        frame_free(pa + i * PAGE_SIZE, 0);
    return pa;
}

void frame_free(uint64_t pa, unsigned order)
{
    uint32_t index = index_of(pa);
    struct frame *f = at(index);
    if (f->state != FRAME_USED || f->order != order || atomic_load(&f->pins))
        panic("frame: bad free of %llx", (unsigned long long)pa);
    atomic_fetch_add(&free_count, UINT64_C(1) << order);
    unsigned core = machine_core();
    if (order == 0) {
        f->state = FRAME_CACHED;
        if (cache[core].n == CACHE) {
            LOCKED(&lock);
            while (cache[core].n > CACHE / 2)
                give(cache[core].index[--cache[core].n], 0);
        }
        cache[core].index[cache[core].n++] = index;
        return;
    }
    LOCKED(&lock);
    give(index, order);
}

void frame_split(uint64_t pa, unsigned order)
{
    for (uint64_t i = 0; i < UINT64_C(1) << order; i++) {
        struct frame *f = frame_of(pa + i * PAGE_SIZE);
        f->state = FRAME_USED;
        f->order = 0;
        atomic_store_explicit(&f->pins, 0, memory_order_relaxed);
        atomic_store_explicit(&f->published, 0, memory_order_relaxed);
    }
}

void frame_pin(uint64_t pa)
{
    atomic_fetch_add_explicit(&frame_of(pa)->pins, 1, memory_order_acq_rel);
}

static void free_orphan(uint64_t pa, struct frame *f)
{
    atomic_store(&f->pins, 0);
    frame_free(pa, 0);
}

void frame_unpin(uint64_t pa)
{
    struct frame *f = frame_of(pa);
    uint32_t was = atomic_fetch_sub_explicit(&f->pins, 1, memory_order_acq_rel);
    if (was == (ORPHANED | 1))
        free_orphan(pa, f);
}

void frame_release(uint64_t pa)
{
    struct frame *f = frame_of(pa);
    uint32_t was = atomic_fetch_or_explicit(&f->pins, ORPHANED, memory_order_acq_rel);
    if (was == 0)
        free_orphan(pa, f);
}

uint64_t frame_free_count(void)
{
    return atomic_load(&free_count);
}

uint64_t frame_total(void)
{
    return atomic_load(&total);
}
