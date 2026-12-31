// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/donate.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/machine.h>
#include <kbase/pager.h>
#include <kbase/sched.h>
#include <kbase/slab.h>
#include <kbase/space.h>
#include <rt/panic.h>
#include <rt/string.h>

#define WAKE_STEP 32
#define CHUNK 64       // pages of an evict or a dirty, and bits of a word
#define SUPPLY_STEP 16 // pages copied with interrupts masked
#define FAIL_STEP 64

// A hole that has been asked for. The slot of its page names it, and it lives
// until the request is answered, supplied over, or nobody waits.
struct page_request {
    alignas(32) struct list_node node; // on the memory's withdrawn list
    struct list_node waiters;          // of struct thread_wait
    struct ipc_call *call;             // held
    uint64_t page;
    bool queued_only; // the pages came: a pager that has taken it may still reply
};
static_assert(sizeof(struct page_request) % 32 == 0);

static struct slab slab = SLAB_INIT(sizeof(struct page_request));

static enum job_result wake_rest(struct work_node *n);

void pager_reset(void)
{
    slab_reset(&slab);
}

void pager_init(struct memory *m)
{
    list_init(&m->mappings);
    list_init(&m->waiters);
    list_init(&m->waking);
    list_init(&m->withdrawn);
    m->wake_job.step = wake_rest;
}

static struct page_request *request_of(uint64_t slot)
{
    return (struct page_request *)(uintptr_t)(slot & ~SLOT_FLAGS);
}

static void record_free(struct memory *m, struct page_request *r)
{
    slab_free(&slab, r);
    account_uncharge(m->object.payer, sizeof *r);
}

// ---- waking ----

static void splice(struct list_node *to, struct list_node *from)
{
    if (list_empty(from))
        return;
    from->next->prev = to->prev;
    to->prev->next = from->next;
    from->prev->next = to;
    to->prev = from->prev;
    list_init(from);
}

// Under m->lock: up to a step of the woken. A wait another has claimed stays:
// its winner unlinks it.
static void wake_step(struct memory *m)
{
    unsigned n = 0;
    for (struct list_node *at = m->waking.next, *next; at != &m->waking && n < WAKE_STEP;
         at = next, n++) {
        next = at->next;
        wait_wake(wait_thread(at), WAIT_EVENT, 0, 0);
    }
}

bool pager_waking(const struct memory *m)
{
    return wait_list_armed(&m->waking);
}

static void wake(struct memory *m, struct list_node *list)
{
    splice(&m->waking, list);
    wake_step(m);
    // A memory being destroyed cannot be held: its destructor goes on.
    if (pager_waking(m) && !m->wake_queued && object_hold(&m->object)) {
        m->wake_queued = true;
        work_queue(&m->wake_job, QUEUE_NOTIFY);
    }
}

static enum job_result wake_rest(struct work_node *n)
{
    struct memory *m = CONTAINER_OF(n, struct memory, wake_job);
    {
        LOCKED(&m->lock);
        wake_step(m);
        if (pager_waking(m))
            return JOB_AGAIN;
        m->wake_queued = false;
    }
    object_drop(&m->object);
    return JOB_PARKED;
}

void pager_wake_all(struct memory *m)
{
    wake(m, &m->waiters);
}

// Releases m->lock. Ended only by a wake: the call or instruction runs again and
// looks at the memory afresh. A wait on the operator's work donates to it.
static uint32_t block(struct memory *m, struct list_node *list, enum page_wait how)
{
    if (list == &m->waiters && m->operator)
        donate_begin(sched_current(), m->operator);
    thread_block(&(struct wait_args){.list = list,
                                     .lock = &m->lock,
                                     .source = &m->object,
                                     .outcome = how == PAGE_FAULT ? OUTCOME_NONE : OUTCOME_REWIND});
    return WAIT_BLOCKED;
}

// ---- page requests ----

// The reply's tag is the verdict: 0 retry, 1 fail (M01-1 §3.5).
static uint32_t verdict(const struct vx_msg *reply)
{
    return reply->tag <= 1 && !reply->handles ? VX_OK : VX_INVALID;
}

// The request's call is done: answered, or its endpoint or token went.
static void answered(struct ipc_call *c, uint32_t status, const struct vx_msg *reply)
{
    struct weak w = {(uint32_t)c->context[0], (uint32_t)c->context[1], VX_KIND_MEMORY};
    struct memory *m = (struct memory *)object_pin(w);
    if (!m)
        return;
    struct page_request *r = nullptr;
    {
        LOCKED(&m->lock);
        uint64_t *slot;
        memory_slot(m, c->context[2], false, &slot);
        // Never the record itself: it may have gone, or be another's now.
        if (slot && *slot & SLOT_REQUEST && request_of(*slot)->call == c) {
            r = request_of(*slot);
            *slot = status == VX_OK && reply->tag == 0 ? 0 : SLOT_FAILED;
            wake(m, &r->waiters);
        }
    }
    if (r) {
        object_drop(&r->call->object);
        record_free(m, r);
    }
    object_unpin(&m->object);
}

static const struct ipc_kernel_ops request_ops = {.verdict = verdict, .done = answered};

// Under m->lock: asks the pager for page n. VX_OK with *out made, else
// MEMORY_FAILED (no pager), VX_BUDGET or VX_NO_MEMORY.
static uint32_t request(struct memory *m, uint64_t n, bool write, struct page_request **out)
{
    struct endpoint *e = (struct endpoint *)object_pin(m->pager);
    if (!e)
        return MEMORY_FAILED;
    uint64_t *slot;
    struct page_request *r = nullptr;
    uint32_t status = memory_slot(m, n, true, &slot);
    if (status == VX_OK)
        status = account_charge(m->object.payer, sizeof *r);
    if (status == VX_OK && !(r = slab_alloc(&slab))) {
        account_uncharge(m->object.payer, sizeof *r);
        status = VX_NO_MEMORY;
    }
    if (status == VX_OK) {
        list_init(&r->waiters);
        r->page = n;
        struct weak w = object_weak(&m->object);
        const uint64_t context[4] = {w.index, w.generation, n, 0};
        const struct vx_msg msg = {
            .tag = VX_TAG_PAGE_WANTED,
            .words = 4,
            .word = {sched_current()->id, n, 1, write ? VX_PAGE_WANTED_WRITE : 0}};
        status = ipc_kernel_request(e, m->cookie, &msg, m->object.payer, &request_ops, context,
                                    &r->call);
        if (status == VX_REVOKED)
            status = MEMORY_FAILED;
        if (status != VX_OK)
            record_free(m, r);
    }
    object_unpin(&e->object);
    if (status == VX_OK) {
        *slot = (uint64_t)(uintptr_t)r | SLOT_REQUEST;
        *out = r;
    }
    return status;
}

uint32_t memory_resolve(struct memory *m, uint64_t n, bool write, enum page_wait how, uint64_t *pa)
{
    uint64_t *slot;
    if (m->flags & MEMORY_WINDOW)
        return n < m->pages ? memory_page(m, n, false, pa) : (uint32_t)VX_INVALID;
    memory_slot(m, n, false, &slot);
    if (slot && *slot & SLOT_PRESENT) {
        if (*slot & SLOT_BUSY) {
            if (how != PAGE_NO_WAIT)
                return block(m, &m->waiters, how);
            return VX_INVALID;
        }
        if (write && m->flags & VX_MEM_PAGED)
            *slot |= SLOT_DIRTY;
        *pa = *slot & SLOT_FRAME;
        return VX_OK;
    }
    if (!(m->flags & VX_MEM_PAGED))
        return memory_page(m, n, true, pa);
    if (slot && *slot == SLOT_FAILED)
        return MEMORY_FAILED;
    if (how == PAGE_NO_WAIT)
        return VX_INVALID;
    struct page_request *r;
    if (slot && *slot & SLOT_REQUEST) {
        r = request_of(*slot);
    } else {
        uint32_t status = request(m, n, write, &r);
        if (status != VX_OK)
            return status;
    }
    struct thread *t = sched_current();
    t->paging = object_weak(&m->object);
    t->paging_page = n;
    return block(m, &r->waiters, how);
}

bool memory_entry_writable(struct memory *m, uint64_t n)
{
    if (!(m->flags & VX_MEM_PAGED))
        return true;
    uint64_t *slot;
    memory_slot(m, n, false, &slot);
    return slot && (*slot & (SLOT_DIRTY | SLOT_BUSY)) == SLOT_DIRTY;
}

void pager_cut(struct memory *m, uint64_t *slot)
{
    struct page_request *r = request_of(*slot);
    *slot = 0;
    r->queued_only = false;
    list_insert_before(&m->withdrawn, &r->node);
    wake(m, &r->waiters);
}

void pager_reap(struct memory *m)
{
    for (;;) {
        struct page_request *r = nullptr;
        {
            LOCKED(&m->lock);
            if (!list_empty(&m->withdrawn)) {
                r = CONTAINER_OF(m->withdrawn.next, struct page_request, node);
                list_remove(&r->node);
            }
        }
        if (!r)
            return;
        ipc_kernel_withdraw(r->call, r->queued_only);
        object_drop(&r->call->object);
        record_free(m, r);
    }
}

void pager_abandon(struct thread *t)
{
    if (!t->paging.kind)
        return;
    struct memory *m = (struct memory *)object_pin(t->paging);
    t->paging = (struct weak){0};
    if (!m)
        return;
    {
        LOCKED(&m->lock);
        uint64_t *slot;
        memory_slot(m, t->paging_page, false, &slot);
        if (slot && *slot & SLOT_REQUEST && !wait_list_armed(&request_of(*slot)->waiters))
            pager_cut(m, slot);
    }
    pager_reap(m);
    object_unpin(&m->object);
}

// ---- the operator ----

uint32_t memory_claim(struct memory *m, uint32_t op, enum page_wait how)
{
    lock_acquire(&m->lock);
    if (m->operation) {
        // A resize while the memory is supplied is refused, not queued.
        bool refuse = op == VX_OP_mem_resize && m->operation == VX_OP_mem_supply;
        if (!refuse && how != PAGE_NO_WAIT)
            return block(m, &m->waiters, how);
        lock_release(&m->lock);
        return VX_BUSY;
    }
    m->operation = op;
    m->operator = how == PAGE_NO_WAIT ? nullptr : sched_current();
    lock_release(&m->lock);
    return VX_OK;
}

void memory_unclaim(struct memory *m)
{
    m->operation = 0;
    m->operator = nullptr;
    pager_wake_all(m);
}

// ---- the operations ----

static uint64_t *present_slot(struct memory *m, uint64_t n)
{
    uint64_t *slot;
    memory_slot(m, n, false, &slot);
    return slot && *slot & SLOT_PRESENT ? slot : nullptr;
}

static bool pinned(uint64_t slot)
{
    return atomic_load(&frame_of(slot & SLOT_FRAME)->pins) != 0;
}

// Marks what of the chunk at `at` the operation takes, and makes it busy.
static void select_chunk(struct memory *m, struct pager_op *p, uint64_t at, unsigned count,
                         bool evict)
{
    p->busy = p->report = 0;
    for (unsigned i = 0; i < count; i++) {
        uint64_t *slot;
        memory_slot(m, at + i, false, &slot);
        if (!slot)
            continue;
        if (*slot == SLOT_FAILED && evict)
            *slot = 0;
        if (!(*slot & SLOT_PRESENT) || !(*slot & SLOT_DIRTY) != evict)
            continue;
        if (!pinned(*slot)) {
            *slot |= SLOT_BUSY;
            p->busy |= UINT64_C(1) << i;
        } else if (!evict) {
            p->report |= UINT64_C(1) << i; // and it stays dirty
        }
    }
}

// The chunk's entries are gone, or write-protected, and flushed.
static void finish_chunk(struct memory *m, struct pager_op *p, uint64_t at, bool evict)
{
    for (unsigned i = 0; i < CHUNK; i++) {
        uint64_t *slot = p->busy & UINT64_C(1) << i ? present_slot(m, at + i) : nullptr;
        if (!slot)
            continue;
        if (evict && !(*slot & SLOT_DIRTY) && !pinned(*slot)) {
            memory_release_page(m, slot);
            p->result++;
        } else if (evict) {
            *slot &= ~SLOT_BUSY;
        } else {
            p->report |= UINT64_C(1) << i;
            *slot &= ~(SLOT_BUSY | (pinned(*slot) ? 0 : SLOT_DIRTY));
        }
    }
    p->busy = 0;
    pager_wake_all(m); // whoever met a busy page
}

// A chunk of an evict or a dirty: chosen, walked and finished, a step each.
static void chunked(struct memory *m, struct pager_op *p, uint64_t first, uint64_t pages,
                    bool evict)
{
    uint64_t at = first + p->next;
    unsigned count = pages - p->next < CHUNK ? (unsigned)(pages - p->next) : CHUNK;
    if (p->phase == 0) {
        LOCKED(&m->lock);
        select_chunk(m, p, at, count, evict);
        p->phase = 1;
        return;
    }
    if (p->phase == 1) {
        if (!p->busy || space_walk(m, &p->walk, at, at + count, evict))
            p->phase = 2;
        return;
    }
    {
        LOCKED(&m->lock);
        finish_chunk(m, p, at, evict);
    }
    if (!evict)
        space_pins_write(&p->out, p->next / CHUNK * sizeof p->report, &p->report, sizeof p->report);
    p->next += count;
    p->phase = 0;
}

// Fills the hole at page n from page `from` of the source, zeroes if it has
// none. VX_OK, VX_BUDGET or VX_NO_MEMORY.
static uint32_t supply_page(struct memory *m, struct pager_op *p, uint64_t n, uint64_t from)
{
    struct memory *source = p->source;
    uint64_t pa = 0;
    {
        // Pinned, so that it stays while only the target's lock is held.
        LOCKED(&source->lock);
        uint64_t *slot = from < source->pages ? present_slot(source, from) : nullptr;
        if (slot) {
            pa = *slot & SLOT_FRAME;
            frame_pin(pa);
        }
    }
    uint32_t status = VX_OK;
    {
        LOCKED(&m->lock);
        uint64_t *slot;
        status = memory_slot(m, n, true, &slot);
        if (status == VX_OK && !(*slot & SLOT_PRESENT)) {
            uint64_t frame;
            status = memory_frame(m, &frame);
            if (status == VX_OK) {
                if (pa)
                    memcpy(machine_phys(frame), machine_phys(pa), PAGE_SIZE);
                if (*slot & SLOT_REQUEST) {
                    struct page_request *r = request_of(*slot);
                    r->queued_only = true;
                    list_insert_before(&m->withdrawn, &r->node);
                    wake(m, &r->waiters);
                }
                *slot = frame | SLOT_PRESENT;
                p->result++;
            }
        }
    }
    if (pa)
        frame_unpin(pa);
    return status;
}

static uint32_t fail_page(struct memory *m, uint64_t n)
{
    LOCKED(&m->lock);
    uint64_t *slot;
    uint32_t status = memory_slot(m, n, true, &slot);
    if (status != VX_OK || *slot & SLOT_PRESENT)
        return status;
    if (*slot & SLOT_REQUEST) {
        struct page_request *r = request_of(*slot);
        r->queued_only = true;
        list_insert_before(&m->withdrawn, &r->node);
        wake(m, &r->waiters);
    }
    *slot = SLOT_FAILED;
    return VX_OK;
}

static void release_claim(struct memory *m, struct pager_op *p)
{
    {
        LOCKED(&m->lock);
        memory_unclaim(m);
    }
    p->claimed = false;
}

uint32_t pager_step(struct thread *t, bool *done)
{
    struct op *op = &t->op;
    struct pager_op *p = &op->page;
    struct memory *m = op->memory;
    uint64_t first = op->arg[1] / PAGE_SIZE, pages;
    uint32_t status = VX_OK;
    *done = false;
    switch (op->number) {
    case VX_OP_mem_supply:
        pages = op->arg[4];
        for (unsigned i = 0; i < SUPPLY_STEP && p->next < pages && status == VX_OK; i++) {
            status = supply_page(m, p, first + p->next, op->arg[3] / PAGE_SIZE + p->next);
            p->next++;
        }
        break;
    case VX_OP_mem_fail:
        pages = op->arg[2];
        for (unsigned i = 0; i < FAIL_STEP && p->next < pages && status == VX_OK; i++)
            status = fail_page(m, first + p->next++);
        break;
    default:
        pages = op->arg[2];
        chunked(m, p, first, pages, op->number == VX_OP_mem_evict);
        break;
    }
    pager_reap(m);
    if (status == VX_OK && p->next < pages)
        return VX_OK;
    release_claim(m, p);
    *done = true;
    return status;
}

void pager_op_abort(struct op *op)
{
    struct pager_op *p = &op->page;
    struct memory *m = op->memory;
    if (p->claimed) {
        space_walk_abort(m, &p->walk);
        {
            LOCKED(&m->lock);
            uint64_t at = op->arg[1] / PAGE_SIZE + p->next;
            for (unsigned i = 0; i < CHUNK; i++) {
                uint64_t *slot = p->busy & UINT64_C(1) << i ? present_slot(m, at + i) : nullptr;
                if (slot)
                    *slot &= ~SLOT_BUSY; // marks stay set
            }
            p->busy = 0;
        }
        release_claim(m, p);
        pager_reap(m);
    }
    space_unpin(&p->out);
}
