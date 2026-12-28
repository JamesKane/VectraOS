// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/thread.h>
#include <rt/panic.h>

enum { REAP_HANDLES, REAP_MAPPINGS, REAP_TABLES };
#define WALK_STEP 64

void (*domain_first_ended)(uint32_t cause, uint64_t code);
static _Atomic uint64_t next_id = 1;
static uint64_t support[3];
static unsigned support_pages;

void domain_support(const uint64_t *frames, unsigned count)
{
    support_pages = count < 3 ? count : 3;
    for (unsigned i = 0; i < support_pages; i++)
        support[i] = frames[i];
}

static void queue_job(struct domain *d)
{
    object_queue(&d->object, QUEUE_NOTIFY);
}

void domain_kill(struct domain *d, uint32_t cause, uint64_t code)
{
    if (!domstate_kill(&d->state))
        return;
    // The one caller that won: only it writes these, and the job reads them
    // after the queue.
    d->cause = cause;
    d->end_code = code;
    queue_job(d);
}

bool domain_is_dead(struct domain *d)
{
    return DOMSTATE_PHASE(mc_load(&d->state, memory_order_acquire)) == DOMAIN_DEAD;
}

static bool is_ancestor(const struct domain *a, const struct domain *of)
{
    for (const struct domain *d = of->parent; d; d = d->parent) {
        if (d == a)
            return true;
    }
    return false;
}

// Only the handles that ancestors hold with MANAGE keep a domain: two domains
// holding each other keep nothing alive (M01-2 §2.2).
static void entry(struct object *o, struct object *owner, uint32_t rights, int delta)
{
    struct domain *d = (struct domain *)o;
    if (!(rights & VX_R_MANAGE) || !is_ancestor((struct domain *)owner, d))
        return;
    if (delta > 0)
        atomic_fetch_add(&d->managers, 1);
    else if (atomic_fetch_sub(&d->managers, 1) == 1 && d->parent)
        domain_kill(d, VX_CAUSE_KILLED, VX_END_ABANDONED);
}

// Marks up to a step of threads. A cursor keeps the place in the list, and the
// lock is held only to pin each one. True when the list has been walked.
static bool walk_threads(struct domain *d)
{
    for (unsigned n = 0; n < WALK_STEP; n++) {
        struct thread *t;
        {
            LOCKED(&d->thread_lock);
            if (!d->walking) {
                d->walking = true;
                d->cursor.next = d->threads.next;
                d->cursor.prev = &d->threads;
                d->threads.next->prev = &d->cursor;
                d->threads.next = &d->cursor;
            }
            struct list_node *node = d->cursor.next;
            if (node == &d->threads) {
                d->cursor.prev->next = d->cursor.next;
                d->cursor.next->prev = d->cursor.prev;
                d->walking = false;
                return true;
            }
            // The cursor moves past the thread.
            d->cursor.prev->next = node;
            node->prev = d->cursor.prev;
            d->cursor.next = node->next;
            node->next->prev = &d->cursor;
            node->next = &d->cursor;
            d->cursor.prev = node;
            t = THREAD_OF_NODE(node);
            life_wait_pin(&t->object.life); // it is listed, so not dead
        }
        thread_kill(t);
        object_unpin(&t->object);
    }
    return false;
}

// One step of the reap job, or the destructor once the domain has been reaped.
static enum job_result step(struct object *o)
{
    struct domain *d = (struct domain *)o;
    if (life_dead(&o->life)) {
        if (d->parent)
            object_drop(&d->parent->object);
        return JOB_DESTROYED;
    }
    enum domain_phase phase = DOMSTATE_PHASE(mc_load(&d->state, memory_order_acquire));
    if (phase == DOMAIN_WALKING) {
        if (!walk_threads(d))
            return JOB_AGAIN;
        return domstate_walked(&d->state) ? JOB_RECLAIM : JOB_PARKED;
    }
    if (phase != DOMAIN_REAPING)
        panic("domain: job in phase %u", (unsigned)phase);
    // The last thread may have queued this on the notify queue.
    switch (d->reap_step) {
    case REAP_HANDLES:
        if (handle_close_all(&d->handles, 64))
            d->reap_step = REAP_MAPPINGS;
        return JOB_AGAIN;
    case REAP_MAPPINGS:
        if (space_close(&d->space))
            d->reap_step = REAP_TABLES;
        return JOB_AGAIN;
    default:
        space_destroy(&d->space);
        handle_destroy(&d->handles);
        account_end(d->account);
        mc_store(&d->state, DOMSTATE(DOMAIN_DEAD, 0), memory_order_release);
        if (!d->parent && domain_first_ended)
            domain_first_ended(d->cause, d->end_code);
        object_drop(o); // its ref on itself
        return JOB_PARKED;
    }
}

void domain_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct domain), .queue = QUEUE_RECLAIM, .step = step, .entry = entry};
    object_register(VX_KIND_DOMAIN, &ops);
}

// account is the new domain's own; on failure the caller ends it.
static uint32_t make(struct domain *parent, struct account *payer, struct account *account,
                     uint32_t authorities, uint32_t max_priority, struct domain **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_DOMAIN, payer, &o);
    if (status != VX_OK)
        return status;
    struct domain *d = (struct domain *)o;
    d->account = account;
    d->thread_lock = (struct lock)LOCK_INIT(RANK_LEAF);
    d->threads.next = d->threads.prev = &d->threads;
    d->id = atomic_fetch_add(&next_id, 1);
    d->authorities = authorities;
    d->max_priority = max_priority;
    mc_store(&d->state, DOMSTATE(DOMAIN_LIVE, 0), memory_order_relaxed);
    status = handle_init(&d->handles, o, account);
    if (status == VX_OK)
        status = space_init(&d->space, o, account);
    // Outside the user window: no mapping call can name it.
    for (unsigned i = 0; status == VX_OK && i < support_pages; i++)
        status =
            pt_map(&d->space.pt, VX_SUPPORT_PAGE + i * PAGE_SIZE, support[i], PT_READ, PT_NORMAL);
    if (status != VX_OK) {
        space_destroy(&d->space);
        handle_destroy(&d->handles);
        // Never found: its slot goes without a destructor.
        object_end_unpublished(o);
        return status;
    }
    if (parent && !object_hold(&parent->object))
        panic("domain: a parent creating a child is referenced");
    d->parent = parent;
    if (!object_hold(o))
        panic("domain: a new domain holds itself");
    *out = d;
    return VX_OK;
}

uint32_t domain_first(uint64_t budget, struct domain **out)
{
    struct account *account = account_root(budget);
    if (!account)
        return VX_NO_MEMORY;
    uint32_t status = make(nullptr, account, account, VX_AUTH_ALL, VX_PRIORITIES - 1, out);
    if (status != VX_OK)
        account_end(account);
    return status;
}

uint32_t domain_new(struct domain *parent, uint32_t authorities, uint32_t max_priority,
                    uint64_t budget, struct domain **out)
{
    struct account *account;
    uint32_t status = account_child(parent->account, budget, &account);
    if (status != VX_OK)
        return status;
    status = make(parent, parent->account, account, authorities, max_priority, out);
    if (status != VX_OK)
        account_end(account);
    return status;
}
