// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/donate.h>
#include <kbase/sched.h>

static struct lock donation_lock = LOCK_INIT(RANK_DONATION);

#define DONOR_OF(n) CONTAINER_OF(n, struct thread, donating)

// All below under the donation lock.

static bool count_in(struct thread *h, uint8_t p)
{
    if (h->donor_count[p] == UINT16_MAX)
        return false;
    h->donor_count[p]++;
    h->donor_bits[p / 64] |= UINT64_C(1) << (p % 64);
    return true;
}

static void count_out(struct thread *h, uint8_t p)
{
    if (!--h->donor_count[p])
        h->donor_bits[p / 64] &= ~(UINT64_C(1) << (p % 64));
}

// max(own, highest donor). True if it changed.
static bool recompute(struct thread *t)
{
    uint8_t p = t->base_priority;
    for (int w = VX_PRIORITIES / 64 - 1; w >= 0; w--) {
        if (t->donor_bits[w]) {
            int top = w * 64 + 63 - __builtin_clzll(t->donor_bits[w]);
            if (top > p)
                p = (uint8_t)top;
            break;
        }
    }
    if (p == atomic_load(&t->priority))
        return false;
    atomic_store(&t->priority, p);
    // After the store: the enqueuer reads it after storing queued_core.
    sched_requeue(t);
    return true;
}

// t's donors or own priority have changed: what follows goes along the chain it
// is blocked in.
static void follow(struct thread *t)
{
    for (unsigned link = 0; t && link <= DONATION_CHAIN; link++) {
        if (!recompute(t))
            return;
        struct thread *h = atomic_load(&t->blocked_on);
        if (h) {
            uint8_t p = atomic_load(&t->priority);
            if (p != t->donated_at && count_in(h, p)) {
                count_out(h, t->donated_at);
                t->donated_at = p;
            }
        }
        t = h;
    }
}

void donate_begin(struct thread *donor, struct thread *holder)
{
    LOCKED(&donation_lock);
    if (donor == holder || holder->no_donors || atomic_load(&donor->blocked_on))
        return;
    uint8_t p = atomic_load(&donor->priority);
    if (!count_in(holder, p))
        return;
    donor->donated_at = p;
    atomic_store(&donor->blocked_on, holder);
    list_insert_before(&holder->donors, &donor->donating);
    follow(holder);
}

static void detach(struct thread *donor, struct thread *holder)
{
    count_out(holder, donor->donated_at);
    list_remove(&donor->donating);
    atomic_store(&donor->blocked_on, nullptr);
}

void donate_end(struct thread *donor)
{
    // Most waits donate nothing: no lock for them.
    if (!atomic_load(&donor->blocked_on))
        return;
    LOCKED(&donation_lock);
    struct thread *h = atomic_load(&donor->blocked_on);
    if (!h)
        return;
    detach(donor, h);
    follow(h);
}

void donate_base(struct thread *t, uint8_t base)
{
    LOCKED(&donation_lock);
    t->base_priority = base;
    follow(t);
}

// One step of detaching an ended holder's donors. True when none are left.
static bool detach_step(struct thread *h)
{
    LOCKED(&donation_lock);
    for (unsigned n = 0; n < DETACH_STEP && !list_empty(&h->donors); n++)
        detach(DONOR_OF(h->donors.next), h);
    return list_empty(&h->donors);
}

static enum job_result detach_rest(struct work_node *n)
{
    struct thread *t = CONTAINER_OF(n, struct thread, detach_job);
    if (!detach_step(t))
        return JOB_AGAIN;
    object_unpin(&t->object);
    return JOB_PARKED;
}

void donate_retire(struct thread *t)
{
    donate_end(t);
    bool more;
    {
        LOCKED(&donation_lock);
        t->no_donors = true;
        more = !list_empty(&t->donors);
    }
    if (more && !detach_step(t)) {
        life_wait_pin(&t->object.life); // the slot stays while donors name it
        work_queue(&t->detach_job, QUEUE_NOTIFY);
    }
}

void donate_thread_init(struct thread *t, uint8_t base)
{
    list_init(&t->donors);
    t->base_priority = base;
    atomic_store(&t->priority, base);
    t->detach_job.step = detach_rest;
}
