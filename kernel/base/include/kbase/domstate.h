// SPDX-License-Identifier: BSD-2-Clause
// A domain's state and the count of its threads in one word (M01-2 §4.1). The
// job that reaps it is queued at one place at a time.
#pragma once
#include <check/mc.h>

enum domain_phase : uint32_t {
    DOMAIN_LIVE,
    DOMAIN_WALKING, // the job is marking threads
    DOMAIN_WAITING, // threads are still ending
    DOMAIN_REAPING,
    DOMAIN_DEAD,
};

#define DOMSTATE(phase, count) ((uint32_t)(phase) << 29 | (count))
#define DOMSTATE_PHASE(s) ((enum domain_phase)((s) >> 29))
#define DOMSTATE_COUNT(s) ((s) & 0x1FFFFFFFu)

// A thread joins. False unless the domain is live.
[[nodiscard]] static inline bool domstate_count_in(mc_u32 *word)
{
    uint32_t s = mc_load(word, memory_order_relaxed);
    do {
        if (DOMSTATE_PHASE(s) != DOMAIN_LIVE)
            return false;
    } while (!mc_cas(word, &s, s + 1, memory_order_acq_rel, memory_order_relaxed));
    return true;
}

// True for the caller that must queue the job.
[[nodiscard]] static inline bool domstate_kill(mc_u32 *word)
{
    uint32_t s = mc_load(word, memory_order_relaxed);
    do {
        if (DOMSTATE_PHASE(s) != DOMAIN_LIVE)
            return false;
    } while (!mc_cas(word, &s, DOMSTATE(DOMAIN_WALKING, DOMSTATE_COUNT(s)), memory_order_acq_rel,
                     memory_order_relaxed));
    return true;
}

// A thread leaves. True if the caller must queue the job: the last thread of a
// live domain ends it, and the last one a walk left behind wakes the job.
// *ended: this call ended the domain, so its cause and code are the caller's to
// write, before the job is queued. Nobody else has them, as with domstate_kill.
[[nodiscard]] static inline bool domstate_count_out(mc_u32 *word, bool *ended)
{
    uint32_t s = mc_load(word, memory_order_relaxed), next;
    bool queue;
    do {
        uint32_t count = DOMSTATE_COUNT(s) - 1;
        enum domain_phase phase = DOMSTATE_PHASE(s);
        queue = !count && (phase == DOMAIN_LIVE || phase == DOMAIN_WAITING);
        *ended = !count && phase == DOMAIN_LIVE;
        if (queue)
            phase = phase == DOMAIN_LIVE ? DOMAIN_WALKING : DOMAIN_REAPING;
        next = DOMSTATE(phase, count);
    } while (!mc_cas(word, &s, next, memory_order_acq_rel, memory_order_relaxed));
    return queue;
}

// The job has marked every thread. It is already off its queue. True if it goes
// on to reap; false if the last thread will queue it.
[[nodiscard]] static inline bool domstate_walked(mc_u32 *word)
{
    uint32_t s = mc_load(word, memory_order_relaxed);
    enum domain_phase next;
    do {
        next = DOMSTATE_COUNT(s) ? DOMAIN_WAITING : DOMAIN_REAPING;
    } while (!mc_cas(word, &s, DOMSTATE(next, DOMSTATE_COUNT(s)), memory_order_acq_rel,
                     memory_order_relaxed));
    return next == DOMAIN_REAPING;
}
