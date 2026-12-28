// SPDX-License-Identifier: BSD-2-Clause
// The two ends of an object (M01-2 §2.2): "ended", after which it cannot be
// pinned, and "free", when also nothing pins it and its slot may be reused.
// Written over the model checker's atomics, so the checker runs this code.
#pragma once
#include <check/mc.h>

// state: generation:32, dead:1, pins:31.
struct lifetime {
    mc_u64 state;
    mc_u32 refs; // handles and holds; above 0 they keep one pin between them
};

#define LIFE_DEAD (UINT64_C(1) << 31)
#define LIFE_PINS (LIFE_DEAD - 1)
#define LIFE_GENERATION_MAX UINT32_MAX

static inline uint32_t life_generation(struct lifetime *l)
{
    return (uint32_t)(mc_load(&l->state, memory_order_relaxed) >> 32);
}

// A new object: one ref, and the refs' pin.
static inline void life_init(struct lifetime *l, uint32_t generation)
{
    mc_store(&l->refs, 1, memory_order_relaxed);
    mc_store(&l->state, (uint64_t)generation << 32 | 1, memory_order_release);
}

// Follows a weak reference.
static inline bool life_pin(struct lifetime *l, uint32_t generation)
{
    uint64_t s = mc_load(&l->state, memory_order_relaxed);
    do {
        if ((uint32_t)(s >> 32) != generation || s & LIFE_DEAD)
            return false;
    } while (!mc_cas(&l->state, &s, s + 1, memory_order_acquire, memory_order_relaxed));
    return true;
}

static inline bool life_dead(struct lifetime *l)
{
    return mc_load(&l->state, memory_order_acquire) & LIFE_DEAD;
}

// For a link made under the object's lock while it is not dead.
static inline void life_wait_pin(struct lifetime *l)
{
    mc_fetch_add(&l->state, 1, memory_order_relaxed);
}

// True if the caller must now free the slot.
[[nodiscard]] static inline bool life_unpin(struct lifetime *l)
{
    uint64_t was = mc_fetch_add(&l->state, (uint64_t)-1, memory_order_acq_rel);
    return (was & LIFE_DEAD) && (was & LIFE_PINS) == 1;
}

// Ends the object and takes a pin for its destructor. True for the one caller
// that did: it queues the destructor.
[[nodiscard]] static inline bool life_end(struct lifetime *l)
{
    uint64_t s = mc_load(&l->state, memory_order_relaxed);
    do {
        if (s & LIFE_DEAD)
            return false;
    } while (
        !mc_cas(&l->state, &s, (s | LIFE_DEAD) + 1, memory_order_acq_rel, memory_order_relaxed));
    return true;
}

// A hold on a pinned object. False once the last ref has gone.
[[nodiscard]] static inline bool life_hold(struct lifetime *l)
{
    uint32_t n = mc_load(&l->refs, memory_order_relaxed);
    do {
        if (!n)
            return false;
    } while (!mc_cas(&l->refs, &n, n + 1, memory_order_relaxed, memory_order_relaxed));
    return true;
}

// Drops a ref. True if it was the last: the caller then ends the object, if its
// kind ends so, and unpins the refs' pin.
[[nodiscard]] static inline bool life_drop(struct lifetime *l)
{
    return mc_fetch_add(&l->refs, (uint32_t)-1, memory_order_acq_rel) == 1;
}

// The slot, free. The generation moves on so that old references stay dead.
static inline void life_retire(struct lifetime *l)
{
    uint32_t generation = life_generation(l);
    mc_store(&l->state, (uint64_t)(generation + 1) << 32 | LIFE_DEAD, memory_order_release);
}
