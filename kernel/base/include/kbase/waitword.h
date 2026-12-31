// SPDX-License-Identifier: BSD-2-Clause
// Blocking and waking (M01-4 §4.2): a wait has a serial number, so a waker wins
// only the wait it saw; a thread goes to another core only after its own has
// left it. Written over the model checker's atomics. The operations that block
// come with M2 and are built on these.
#pragma once
#include <check/mc.h>
#include <stdint.h>

// ---- the wait word: serial:56, reason:8 ----

enum wait_reason : uint8_t {
    WAIT_UNARMED,
    WAIT_ARMED,
    WAIT_ARMED_CANCELLABLE,
    // Why it was woken.
    WAIT_EVENT,
    WAIT_TIMEOUT,
    WAIT_CANCELED,
    WAIT_KILLED,
    WAIT_SOURCE_ENDED,
};

#define WAIT_REASON(word) ((enum wait_reason)((word) & 0xff))
#define WAIT_SERIAL(word) ((word) >> 8)

static inline bool wait_armed(uint64_t word)
{
    return WAIT_REASON(word) == WAIT_ARMED || WAIT_REASON(word) == WAIT_ARMED_CANCELLABLE;
}

// The blocking thread, after it is on every queue, under the source's lock: the
// last step. Returns the word.
static inline uint64_t wait_arm(mc_u64 *word, bool cancellable)
{
    uint64_t serial = WAIT_SERIAL(mc_load(word, memory_order_relaxed)) + 1;
#ifdef WAIT_MUTATE_SERIAL
    if (WAIT_MUTATE_SERIAL)
        serial = 1;
#endif
    uint64_t armed = serial << 8 | (cancellable ? WAIT_ARMED_CANCELLABLE : WAIT_ARMED);
    mc_store(word, armed, memory_order_seq_cst);
    return armed;
}

// Wakes the wait that `seen` was read from. Only the winner does the wake.
static inline bool wait_claim(mc_u64 *word, uint64_t seen, enum wait_reason why)
{
    if (!wait_armed(seen) || (why == WAIT_CANCELED && WAIT_REASON(seen) != WAIT_ARMED_CANCELLABLE))
        return false;
    return mc_cas(word, &seen, (seen & ~UINT64_C(0xff)) | why, memory_order_seq_cst,
                  memory_order_seq_cst);
}

// For kill and cancel, which hold no lock, after storing the mark (seq_cst).
// The word is read before the mark: a mark the thread has already taken is not
// used on a later wait.
static inline bool wait_claim_marked(mc_u64 *word, mc_u32 *mark, enum wait_reason why)
{
    for (;;) {
        uint64_t seen = mc_load(word, memory_order_seq_cst);
        if (!wait_armed(seen) ||
            (why == WAIT_CANCELED && WAIT_REASON(seen) != WAIT_ARMED_CANCELLABLE))
            return false;
        if (!mc_load(mark, memory_order_seq_cst))
            return false;
        if (wait_claim(word, seen, why))
            return true;
    }
}

// ---- leaving a core ----

enum on_core : uint32_t {
    OFF_CORE,
    ON_CORE,
    ON_CORE_WANTED, // made ready while its core had not yet left it
};

// The winner of a wake: true if it enqueues the thread itself; false if the
// core still holding it will.
static inline bool on_core_make_ready(mc_u32 *on_core)
{
    // Acquire even when it has left: what it wrote as it went, its registers,
    // is for whoever runs the thread next.
    uint32_t old = mc_load(on_core, memory_order_acquire);
    while (old == ON_CORE) {
        if (mc_cas(on_core, &old, ON_CORE_WANTED, memory_order_acq_rel, memory_order_acquire))
            return false;
    }
    return true;
}

// The leaving core, after its last write to the thread: true if it must enqueue
// it (or end it), having been asked to.
static inline bool on_core_leave(mc_u32 *on_core)
{
    return mc_exchange(on_core, OFF_CORE, memory_order_acq_rel) == ON_CORE_WANTED;
}
