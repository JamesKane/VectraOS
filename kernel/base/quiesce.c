// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/lock.h>
#include <kbase/machine.h>
#include <kbase/quiesce.h>
#include <kbase/window.h>
#include <rt/string.h>
#include <stdatomic.h>

struct set {
    const struct window *window;
    // Operations to replay; 0 while the set is free or being written. A replay
    // reads it first and nothing else of a set that says 0.
    _Atomic uint32_t count;
    struct {
        volatile void *at;
        uint64_t value, mask;
        uint32_t kind, width;
    } op[VX_QUIESCE_OPS_MAX];
};

static struct set sets[QUIESCE_SETS];
static struct lock lock = LOCK_INIT(RANK_LEAF);
// Stands for a window whose holder died with the lease still live: the set
// stays, since the device is still as that holder left it.
static const char orphaned;
#define ORPHAN ((const struct window *)(const void *)&orphaned)

static bool fits(uint64_t x, uint32_t width)
{
    return width == 4 ? x <= UINT32_MAX : x >> (8 * width) == 0;
}

uint32_t quiesce_register(struct window *w, const struct vx_quiesce_op *ops, uint32_t count)
{
    if (count > VX_QUIESCE_OPS_MAX)
        return VX_LIMIT;
    if (w->type != 1 || w->read_only)
        return VX_INVALID;
    struct set made = {.window = w};
    uint64_t length = w->end - w->base;
    // All checked before any is mapped: a mapping is not given back.
    for (uint32_t i = 0; i < count; i++) {
        const struct vx_quiesce_op *o = &ops[i];
        if (o->kind < 1 || o->kind > 3 || (o->width != 1 && o->width != 2 && o->width != 4) ||
            o->offset % o->width || o->offset > length - o->width || !fits(o->value, o->width) ||
            !fits(o->mask, o->width))
            return VX_INVALID;
    }
    for (uint32_t i = 0; i < count; i++) {
        const struct vx_quiesce_op *o = &ops[i];
        // Mapped now: a replay cannot.
        uint64_t pa = w->base + o->offset;
        uint8_t *page = machine_device_page(pa & ~(uint64_t)(PAGE_SIZE - 1));
        if (!page)
            return VX_NO_MEMORY;
        made.op[i].at = page + pa % PAGE_SIZE;
        made.op[i].value = o->value;
        made.op[i].mask = o->mask;
        made.op[i].kind = o->kind;
        made.op[i].width = o->width;
    }
    LOCKED(&lock);
    // Ended since the caller's check: its quiesce_remove may have run already.
    if (life_dead(&w->object.life) || w->destroyed)
        return VX_REVOKED;
    struct set *to = nullptr;
    for (unsigned i = 0; i < QUIESCE_SETS; i++) {
        // The same registers registered again take an orphan's place.
        if (sets[i].window == w ||
            (count && sets[i].window == ORPHAN && sets[i].op[0].at == made.op[0].at)) {
            to = &sets[i];
            break;
        }
        if (!to && !sets[i].window)
            to = &sets[i];
    }
    if (!to)
        return count ? VX_LIMIT : VX_OK;
    atomic_store_explicit(&to->count, 0, memory_order_relaxed);
    atomic_thread_fence(memory_order_release); // before the set changes
    to->window = count ? w : nullptr;
    memcpy(to->op, made.op, sizeof to->op);
    atomic_store_explicit(&to->count, count, memory_order_release);
    return VX_OK;
}

void quiesce_remove(struct window *w)
{
    LOCKED(&lock);
    w->destroyed = true; // no set is made for it from here
    for (unsigned i = 0; i < QUIESCE_SETS; i++) {
        if (sets[i].window != w)
            continue;
        atomic_store_explicit(&sets[i].count, 0, memory_order_release);
        sets[i].window = nullptr;
    }
}

void quiesce_orphan(const struct window *w)
{
    LOCKED(&lock);
    for (unsigned i = 0; i < QUIESCE_SETS; i++)
        if (sets[i].window == w)
            sets[i].window = ORPHAN;
}

static uint32_t load(volatile void *at, uint32_t width)
{
    return width == 1   ? *(volatile uint8_t *)at
           : width == 2 ? *(volatile uint16_t *)at
                        : *(volatile uint32_t *)at;
}

static void store(volatile void *at, uint32_t width, uint32_t value)
{
    if (width == 1)
        *(volatile uint8_t *)at = (uint8_t)value;
    else if (width == 2)
        *(volatile uint16_t *)at = (uint16_t)value;
    else
        *(volatile uint32_t *)at = value;
}

uint32_t quiesce_replay(void)
{
    uint64_t until = machine_now() + QUIESCE_POLL_NS;
    uint32_t ran = 0;
    for (unsigned i = 0; i < QUIESCE_SETS; i++) {
        struct set *s = &sets[i];
        uint32_t count = atomic_load_explicit(&s->count, memory_order_acquire);
        ran += count != 0;
        for (uint32_t k = 0; k < count && k < VX_QUIESCE_OPS_MAX; k++) {
            volatile void *at = s->op[k].at;
            uint32_t width = s->op[k].width, value = (uint32_t)s->op[k].value,
                     mask = (uint32_t)s->op[k].mask;
            machine_dma_barrier();
            if (s->op[k].kind == 1) {
                store(at, width, value);
            } else if (s->op[k].kind == 2) {
                store(at, width, (load(at, width) & ~mask) | (value & mask));
            } else {
                // By the clock, and by count: a dying machine's clock may
                // not move.
                for (uint32_t turn = 0;
                     turn < 1u << 20 && (load(at, width) & mask) != value && machine_now() < until;
                     turn++) {
                }
            }
        }
    }
    machine_dma_barrier();
    return ran;
}

void quiesce_reset(void)
{
    memset(sets, 0, sizeof sets);
}
