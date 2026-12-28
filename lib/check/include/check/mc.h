// SPDX-License-Identifier: BSD-2-Clause
// Atomics that a model checker can take over (M01-2 §5.2). In the system these
// are the C11 operations. With VX_MODEL defined each is a point at which the
// checker chooses what runs next.
#pragma once
#include <stdatomic.h>
#include <stdint.h>

#ifndef VX_MODEL

typedef _Atomic uint32_t mc_u32;
typedef _Atomic uint64_t mc_u64;

#define mc_load(p, order) atomic_load_explicit((p), (order))
#define mc_store(p, v, order) atomic_store_explicit((p), (v), (order))
#define mc_cas(p, expected, v, success, failure)                                                   \
    atomic_compare_exchange_strong_explicit((p), (expected), (v), (success), (failure))
#define mc_exchange(p, v, order) atomic_exchange_explicit((p), (v), (order))
#define mc_fetch_add(p, v, order) atomic_fetch_add_explicit((p), (v), (order))
#define mc_fetch_or(p, v, order) atomic_fetch_or_explicit((p), (v), (order))
#define mc_fence(order) atomic_thread_fence(order)

#else

typedef struct {
    uint32_t value;
} mc_u32;
typedef struct {
    uint64_t value;
} mc_u64;

uint64_t mc_model_load(const void *p, unsigned bytes);
void mc_model_store(void *p, unsigned bytes, uint64_t v, memory_order order);
bool mc_model_cas(void *p, unsigned bytes, uint64_t *expected, uint64_t v);
uint64_t mc_model_rmw(void *p, unsigned bytes, int op, uint64_t v);
void mc_model_fence(memory_order order);

enum { MC_EXCHANGE, MC_ADD, MC_OR };

#define mc_load(p, order) ((typeof((p)->value))mc_model_load((p), sizeof((p)->value)))
#define mc_store(p, v, order) mc_model_store((p), sizeof((p)->value), (v), (order))
#define mc_cas(p, expected, v, success, failure)                                                   \
    ({                                                                                             \
        uint64_t mc_seen = *(expected);                                                            \
        bool mc_won = mc_model_cas((p), sizeof((p)->value), &mc_seen, (v));                        \
        *(expected) = (typeof((p)->value))mc_seen;                                                 \
        mc_won;                                                                                    \
    })
#define mc_exchange(p, v, order)                                                                   \
    ((typeof((p)->value))mc_model_rmw((p), sizeof((p)->value), MC_EXCHANGE, (v)))
#define mc_fetch_add(p, v, order)                                                                  \
    ((typeof((p)->value))mc_model_rmw((p), sizeof((p)->value), MC_ADD, (v)))
#define mc_fetch_or(p, v, order)                                                                   \
    ((typeof((p)->value))mc_model_rmw((p), sizeof((p)->value), MC_OR, (v)))
#define mc_fence(order) mc_model_fence(order)

#endif
