// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/ports.h>
#include <kbase/ipc.h>
#include <kbase/slab.h>
#include <kbase/thread.h>
#include <rt/panic.h>

enum { REAP_HANDLES, REAP_MAPPINGS, REAP_TABLES, REAP_NOTICES };
#define WALK_STEP 64
#define NOTICE_STEP 32
#define PURGE_STEP 8

// On its domain's list by the notice's node, which the endpoint takes over when
// it is posted. Charged to the watcher.
struct watch {
    struct notice notice;
    struct weak endpoint;
    struct account *payer;
};

static struct slab watch_slab = SLAB_INIT(sizeof(struct watch));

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

bool domain_is_live(struct domain *d)
{
    return DOMSTATE_PHASE(mc_load(&d->state, memory_order_acquire)) == DOMAIN_LIVE;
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
static void entry(struct object *o, struct object *owner, uint16_t entry_kind, uint32_t rights,
                  int delta)
{
    (void)entry_kind;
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

// ---- watchers ----

static struct watch *watch_of(struct list_node *n)
{
    return CONTAINER_OF(n, struct watch, notice.node);
}

// No lock held: the record was delivered, or is thrown away.
static void release_watch(struct notice *n)
{
    struct watch *w = CONTAINER_OF(n, struct watch, notice);
    struct account *payer = w->payer;
    slab_free(&watch_slab, w);
    account_uncharge(payer, sizeof *w);
}

// The domain is dead and w is off its list. No lock held.
static void tell(struct domain *d, struct watch *w, struct endpoint *e)
{
    w->notice.word[0] = d->id;
    w->notice.word[1] = d->cause;
    w->notice.word[2] = d->end_code;
    if (!e || !endpoint_post(e, &w->notice))
        release_watch(&w->notice);
}

uint32_t domain_watch(struct domain *d, struct endpoint *e, uint64_t cookie, struct account *payer)
{
    uint32_t status = account_charge(payer, sizeof(struct watch));
    if (status != VX_OK)
        return status;
    struct watch *w = slab_alloc(&watch_slab);
    if (!w) {
        account_uncharge(payer, sizeof *w);
        return VX_NO_MEMORY;
    }
    *w = (struct watch){.notice = {.tag = VX_TAG_DOMAIN_GONE,
                                   .words = 3,
                                   .cookie = cookie,
                                   .release = release_watch},
                        .endpoint = object_weak(&e->object),
                        .payer = payer};
    // Records whose endpoint has ended go, a few at a time: the live ones move
    // to the back, so that later calls reach the rest.
    struct watch *stale[PURGE_STEP];
    unsigned n = 0;
    bool gone;
    {
        LOCKED(&d->watch_lock);
        gone = d->gone;
        if (!gone) {
            for (unsigned i = 0; i < PURGE_STEP && !list_empty(&d->watches); i++) {
                struct watch *old = watch_of(d->watches.next);
                list_remove(&old->notice.node);
                struct object *o = object_pin(old->endpoint);
                if (o) {
                    object_unpin(o);
                    list_insert_before(&d->watches, &old->notice.node);
                } else {
                    stale[n++] = old;
                }
            }
            list_insert_before(&d->watches, &w->notice.node);
        }
    }
    for (unsigned i = 0; i < n; i++)
        release_watch(&stale[i]->notice);
    if (gone) {
        w->notice.word[0] = d->id;
        w->notice.word[1] = d->cause;
        w->notice.word[2] = d->end_code;
        if (!endpoint_post(e, &w->notice)) {
            release_watch(&w->notice);
            return VX_REVOKED;
        }
    }
    return VX_OK;
}

// One step of telling them: the list is the reap job's alone once gone.
static bool tell_step(struct domain *d)
{
    for (unsigned n = 0; n < NOTICE_STEP; n++) {
        if (list_empty(&d->watches))
            return true;
        struct watch *w = watch_of(d->watches.next);
        list_remove(&w->notice.node);
        struct endpoint *e = (struct endpoint *)object_pin(w->endpoint);
        tell(d, w, e);
        if (e)
            object_unpin(&e->object);
    }
    return list_empty(&d->watches);
}

// ---- info and fault binding ----

void domain_status(struct domain *d, struct domain_status *out)
{
    LOCKED(&d->watch_lock);
    bool dead = domain_is_dead(d);
    out->code = dead ? d->end_code : 0;
    out->cause = dead ? d->cause : VX_CAUSE_LIVE;
    out->cpu_ns = atomic_load(&d->cpu_ns);
    // The account's record may go once the reap has begun.
    out->pages = d->settled ? d->end_pages : (account_used(d->account) + PAGE_SIZE - 1) / PAGE_SIZE;
}

void domain_fault_bind(struct domain *d, struct endpoint *e, uint64_t cookie)
{
    LOCKED(&d->watch_lock);
    d->fault_endpoint = e ? object_weak(&e->object) : (struct weak){0};
    d->fault_cookie = e ? cookie : 0;
}

// The reap has given everything back: the last part.
static enum job_result finished(struct domain *d)
{
    if (!d->parent && domain_first_ended)
        domain_first_ended(d->cause, d->end_code);
    object_drop(&d->object); // its ref on itself
    return JOB_PARKED;
}

// One step of the reap job, or the destructor once the domain has been reaped.
static enum job_result step(struct object *o)
{
    struct domain *d = (struct domain *)o;
    if (life_dead(&o->life)) {
        source_end(o);
        account_release(d->account);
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
    if (phase == DOMAIN_DEAD && d->reap_step == REAP_NOTICES)
        return tell_step(d) ? finished(d) : JOB_AGAIN;
    if (phase != DOMAIN_REAPING)
        panic("domain: job in phase %u", (unsigned)phase);
    // The last thread may have queued this on the notify queue.
    switch (d->reap_step) {
    case REAP_HANDLES:
        if (!d->settled) {
            LOCKED(&d->watch_lock);
            d->end_pages = (account_used(d->account) + PAGE_SIZE - 1) / PAGE_SIZE;
            d->settled = true;
        }
        if (handle_close_all(&d->handles, 64))
            d->reap_step = REAP_MAPPINGS;
        return JOB_AGAIN;
    case REAP_MAPPINGS:
        if (space_close(&d->space))
            d->reap_step = REAP_TABLES;
        return JOB_AGAIN;
    default:
        ports_close(d);
        if (d->space.pt.root) {
            space_destroy(&d->space);
            return JOB_AGAIN;
        }
        if (!handle_destroy(&d->handles, SPACE_STEP))
            return JOB_AGAIN;
        account_end(d->account);
        mc_store(&d->state, DOMSTATE(DOMAIN_DEAD, 0), memory_order_release);
        {
            LOCKED(&d->watch_lock);
            d->gone = true;
            source_changed(o);
        }
        if (list_empty(&d->watches))
            return finished(d);
        d->reap_step = REAP_NOTICES;
        return JOB_AGAIN;
    }
}

static struct lock *watch_lock_of(struct object *o)
{
    return &((struct domain *)o)->watch_lock;
}

static struct watchers *watchers_of(struct object *o)
{
    return &((struct domain *)o)->watchers;
}

// Bit 0: dead.
static uint64_t level_of(struct object *o, uint64_t mask, uint64_t threshold)
{
    (void)threshold;
    return ((struct domain *)o)->gone ? mask & 1 : 0;
}

void domain_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct domain), .queue = QUEUE_RECLAIM, .step = step, .entry = entry};
    static const struct source_ops source = {watch_lock_of, watchers_of, level_of};
    source_register(VX_KIND_DOMAIN, &source);
    object_register(VX_KIND_DOMAIN, &ops);
    slab_reset(&watch_slab); // the frames were reinitialised (tests)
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
    d->watch_lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    watchers_init(&d->watchers);
    list_init(&d->watches);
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
        // Both are all but empty: a few steps.
        while (!space_destroy(&d->space)) {
        }
        while (!handle_destroy(&d->handles, SPACE_STEP)) {
        }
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
    if (status != VX_OK) {
        account_end(account);
        account_release(account);
    }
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
    if (status != VX_OK) {
        account_end(account);
        account_release(account);
    }
    return status;
}
