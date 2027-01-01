// SPDX-License-Identifier: BSD-2-Clause
// Stream semantics (M04-2): who holds which identity, what is attached, and the
// records that own their own completion. A unit's tables and queues are its
// backend's.
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/frame.h>
#include <kbase/iommu.h>
#include <kbase/machine.h>
#include <kbase/memory.h>
#include <kbase/pager.h>
#include <kbase/slab.h>
#include <kbase/wait.h>
#include <rt/panic.h>
#include <rt/string.h>

#define STANDING 64 // held on the payer's account while the stream has records
#define LOWEST (UINT64_C(1) << 20)
#define QUENCH_FAULTS 256
#define SECOND UINT64_C(1000000000)
#define ROUTES 32 // not under acpi/acpi.h's IORT_NAMED and IORT_MAPS

enum record_state : uint32_t {
    RECORD_FILLING,
    RECORD_ATTACHED,
    RECORD_DETACHING, // on the stream's unwinding list
    RECORD_PENDING,   // on the unit's, with a seq
    RECORD_FINISHING,
};

// One attach. The list of its stream holds one ref, and a call waiting on it
// another; the last frees it, whatever has become of the stream.
struct attachment {
    struct list_node link;   // in the stream's records, by device address
    struct list_node queued; // unwinding, or pending
    struct stream *stream;
    struct iommu_unit *unit;
    struct account *account;
    struct memory *memory; // held until finished
    uint64_t offset, pages, got, mapped, unmapped, iova, seq;
    uint64_t frames; // a frame of up to STREAM_PAGES addresses
    uint32_t direction;
    enum record_state state; // under the stream's lock, but for pending's
    _Atomic uint32_t refs;
    _Atomic bool gone; // finished: nothing of it is pinned
};

struct stream {
    struct object object;
    struct holding held;     // under its lease
    struct lock lock;        // rank 35
    struct iommu_unit *unit; // null: unconfined
    void *domain;
    uint32_t claim; // in the claims
    uint32_t sids[STREAM_SIDS], sid_count;
    uint32_t segment;
    bool pci, coherent;
    uint64_t base, end; // the reach
    struct account *account;
    struct list_node records, unwinding;
    uint32_t calls;             // attaches filling
    _Atomic uint32_t finishing; // records the unit's job holds
    bool ending, destroyed;
    bool routed;           // its sids point at its domain
    bool parked, owns_job; // the destructor: waiting; the job is its, never to run again
    uint32_t phase;
    uint64_t seq;
    struct work_node job;
    _Atomic bool job_queued;
    _Atomic bool done;
    // Under the unit's lock; an unconfined stream has no faults.
    struct vx_stream_fault fault[STREAM_FAULTS];
    uint32_t fault_first, fault_count;
    uint64_t window_start;
    uint32_t window_faults;
    _Atomic bool quench;
    bool quenched;            // under the stream's lock
    struct bindings *signals; // under the fault lock
};

// Under the registry lock, a leaf.
static struct lock registry = LOCK_INIT(RANK_LEAF);
static _Atomic bool warm; // a warm boot is being made: no stream, no attach
static struct claim {
    bool used;
    struct vx_dma_identity id;
    struct stream *stream; // null once it is orphaned
    struct iommu_unit *unit;
    uint32_t sids[STREAM_SIDS], sid_count;
} claims[IOMMU_CLAIMS];

static struct iommu_unit units[IOMMU_UNITS];
static uint32_t unit_count;
static struct pci_route {
    uint32_t first, count, sid_base;
    struct iommu_unit *unit;
} pci_routes[ROUTES];
static struct named_route {
    char name[56];
    struct iommu_unit *unit;
    uint32_t sids[STREAM_SIDS], n;
} named_routes[ROUTES];
static uint32_t pci_route_count, named_route_count;
static struct iommu_unit *rest;
static uint64_t doorbell; // 0: none
static struct segment {
    uint32_t number, n;
    struct vx_range excluded[IOMMU_EXCLUDED];
} segments[IOMMU_SEGMENTS];
static uint32_t segment_count;

static struct slab records = SLAB_INIT(sizeof(struct attachment));

// ---- what boot found ----

static enum job_result unit_step(struct work_node *n);

uint32_t iommu_add_unit(const struct iommu_ops *ops, void *self, bool up, bool coherent,
                        unsigned bits, struct iommu_unit **out)
{
    if (unit_count == IOMMU_UNITS)
        return VX_LIMIT;
    struct iommu_unit *u = &units[unit_count];
    *u = (struct iommu_unit){.lock = LOCK_INIT(RANK_IOMMU),
                             .ops = ops,
                             .self = self,
                             .up = up,
                             .coherent = coherent,
                             .index = unit_count++,
                             .bits = bits};
    list_init(&u->pending);
    u->job.step = unit_step;
    *out = u;
    return VX_OK;
}

uint32_t iommu_reserve_range(struct iommu_unit *u, uint64_t base, uint64_t length)
{
    if (u->reserved_count == IOMMU_RESERVED)
        return VX_LIMIT;
    u->reserved[u->reserved_count++] = (struct vx_range){base, length};
    return VX_OK;
}

uint32_t iommu_route_pci(uint32_t first, uint32_t count, struct iommu_unit *u, uint32_t sid_base)
{
    if (pci_route_count == ROUTES)
        return VX_LIMIT;
    pci_routes[pci_route_count++] = (struct pci_route){first, count, sid_base, u};
    return VX_OK;
}

uint32_t iommu_route_named(const char *name, struct iommu_unit *u, const uint32_t *sids, uint32_t n)
{
    if (named_route_count == ROUTES || n > STREAM_SIDS || !n)
        return VX_LIMIT;
    struct named_route *r = &named_routes[named_route_count++];
    *r = (struct named_route){.unit = u, .n = n};
    for (size_t i = 0; i + 1 < sizeof r->name && name[i]; i++)
        r->name[i] = name[i];
    memcpy(r->sids, sids, n * sizeof *sids);
    return VX_OK;
}

// Under the registry lock.
static struct segment *segment_of(uint32_t number)
{
    for (uint32_t i = 0; i < segment_count; i++)
        if (segments[i].number == number)
            return &segments[i];
    return nullptr;
}

uint32_t stream_exclude(uint32_t segment, const struct vx_range *ranges, uint32_t n)
{
    if (n > IOMMU_EXCLUDED)
        return VX_INVALID;
    for (uint32_t i = 0; i < n; i++)
        if (!ranges[i].length || ranges[i].base + ranges[i].length < ranges[i].base)
            return VX_INVALID;
    LOCKED(&registry);
    if (segment_of(segment))
        return VX_BUSY;
    if (segment_count == IOMMU_SEGMENTS)
        return VX_LIMIT;
    struct segment *s = &segments[segment_count++];
    s->number = segment;
    s->n = n;
    memcpy(s->excluded, ranges, n * sizeof *ranges);
    return VX_OK;
}

void iommu_route_rest(struct iommu_unit *u)
{
    rest = u;
}

void iommu_set_doorbell(uint64_t pa)
{
    doorbell = pa;
}

// Under the registry lock: the unit and sids of an identity, none for one with
// no unit in front.
static void route(const struct vx_dma_identity *id, struct claim *c)
{
    c->unit = nullptr;
    c->sid_count = 0;
    if (id->type == 1) {
        for (uint32_t i = 0; i < pci_route_count; i++) {
            const struct pci_route *r = &pci_routes[i];
            if (id->requester >= r->first && id->requester - r->first < r->count) {
                c->unit = r->unit;
                c->sids[0] = r->sid_base + (id->requester - r->first);
                c->sid_count = 1;
                return;
            }
        }
    } else if (id->type == 2) {
        for (uint32_t i = 0; i < named_route_count; i++) {
            const struct named_route *r = &named_routes[i];
            if (!memcmp(r->name, id->name, sizeof r->name)) {
                c->unit = r->unit;
                c->sid_count = r->n;
                memcpy(c->sids, r->sids, sizeof c->sids);
                return;
            }
        }
    }
    c->unit = rest;
}

// Under the registry lock: taken by the identity itself, or one of its sids.
static bool taken(const struct claim *want)
{
    for (unsigned i = 0; i < IOMMU_CLAIMS; i++) {
        const struct claim *c = &claims[i];
        if (!c->used)
            continue;
        if (!memcmp(&c->id, &want->id, sizeof c->id))
            return true;
        for (uint32_t a = 0; c->unit && c->unit == want->unit && a < c->sid_count; a++)
            for (uint32_t b = 0; b < want->sid_count; b++)
                if (c->sids[a] == want->sids[b])
                    return true;
    }
    return false;
}

// Claims the identity for s, filling in where it is routed.
static uint32_t claim_identity(struct stream *s, const struct vx_dma_identity *id)
{
    struct claim want = {.used = true, .id = *id, .stream = s};
    LOCKED(&registry);
    if (atomic_load(&warm))
        return VX_BUSY;
    route(id, &want);
    if (id->type == 1 && !segment_of(id->requester >> 16))
        return VX_UNSUPPORTED;
    if (want.unit && !want.unit->up)
        return VX_UNSUPPORTED;
    if (taken(&want))
        return VX_BUSY;
    for (unsigned i = 0; i < IOMMU_CLAIMS; i++) {
        if (claims[i].used)
            continue;
        claims[i] = want;
        s->claim = i;
        s->unit = want.unit;
        s->sid_count = want.sid_count;
        memcpy(s->sids, want.sids, sizeof s->sids);
        return VX_OK;
    }
    return VX_LIMIT;
}

static void release_claim(struct stream *s)
{
    LOCKED(&registry);
    claims[s->claim].used = false;
    claims[s->claim].stream = nullptr;
}

// ---- records ----

static uint64_t *frames_of(const struct attachment *r)
{
    return machine_phys(r->frames);
}

static void unref(struct attachment *r)
{
    if (atomic_fetch_sub(&r->refs, 1) != 1)
        return;
    struct account *account = r->account;
    frame_free(r->frames, 0);
    slab_free(&records, r);
    account_uncharge(account, sizeof *r + PAGE_SIZE);
}

// With no lock held, by whoever moved the record to FINISHING: nothing can
// reach its pages any more.
static void finish(struct stream *s, struct attachment *r)
{
    struct memory *m = r->memory;
    {
        LOCKED(&s->lock);
        for (uint64_t i = 0; i < r->got; i++)
            frame_unpin(frames_of(r)[i]);
        list_remove(&r->link);
        LOCKED(&m->lock);
        m->attached--;
    }
    r->memory = nullptr;
    object_drop(&m->object);
    atomic_store(&r->gone, true);
    unref(r);
}

// The stream's job has something to do.
static void kick(struct stream *s)
{
    if (!atomic_exchange(&s->job_queued, true))
        work_queue(&s->job, QUEUE_NOTIFY);
}

// Under the stream's lock. The destructor parks rather than wait at the head of
// a queue for what may be behind it: whoever clears the last thing queues it.
static void wake_end(struct stream *s)
{
    if (s->parked && !s->calls && s->owns_job) {
        s->parked = false;
        object_queue(&s->object, QUEUE_NOTIFY);
    }
}

// Under the unit's lock.
static void unit_kick(struct iommu_unit *u)
{
    if (!u->job_queued) {
        u->job_queued = true;
        work_queue(&u->job, QUEUE_NOTIFY);
    }
}

// Under the unit's lock: the unit no longer answers. What waits on it stays
// pinned for ever.
static void wedge(struct iommu_unit *u)
{
    u->wedged = true;
    while (!list_empty(&u->pending))
        list_remove(u->pending.next);
}

static enum job_result unit_step(struct work_node *n)
{
    struct iommu_unit *u = CONTAINER_OF(n, struct iommu_unit, job);
    struct attachment *r;
    struct stream *s;
    {
        LOCKED(&u->lock);
        if (list_empty(&u->pending)) {
            u->job_queued = false;
            return JOB_PARKED;
        }
        r = CONTAINER_OF(u->pending.next, struct attachment, queued);
        enum iommu_sync done = u->ops->flushed(u->self, r->seq);
        if (done == IOMMU_WEDGED)
            wedge(u);
        if (done != IOMMU_DONE)
            return JOB_AGAIN;
        list_remove(&r->queued);
        r->state = RECORD_FINISHING;
        s = r->stream;
        atomic_fetch_add(&s->finishing, 1);
    }
    finish(s, r);
    atomic_fetch_sub(&s->finishing, 1);
    return JOB_AGAIN;
}

// One step of a record on the unwinding list. True if it wants another now.
static bool unwind(struct stream *s)
{
    struct attachment *r;
    {
        LOCKED(&s->lock);
        if (list_empty(&s->unwinding))
            return false;
        r = CONTAINER_OF(s->unwinding.next, struct attachment, queued);
        struct iommu_unit *u = s->unit;
        if (u && r->mapped) {
            uint32_t n = r->mapped - r->unmapped > STREAM_STEP
                             ? STREAM_STEP
                             : (uint32_t)(r->mapped - r->unmapped);
            LOCKED(&u->lock);
            if (u->wedged) {
                list_remove(&r->queued); // it stays for ever
                return true;
            }
            if (!u->ops->reserve(u->self, n + 1))
                return true;
            u->ops->unmap(u->self, s->domain, r->iova + r->unmapped * PAGE_SIZE, n);
            r->unmapped += n;
            r->seq = u->ops->flush(u->self);
            if (r->unmapped == r->mapped) {
                list_remove(&r->queued);
                list_insert_before(&u->pending, &r->queued);
                r->state = RECORD_PENDING;
                unit_kick(u);
            }
            return true;
        }
        list_remove(&r->queued);
        r->state = RECORD_FINISHING;
    }
    finish(s, r);
    return true;
}

// A stream that faults for ever is cut off: its ids reach nothing until it ends.
static bool cut_off(struct stream *s)
{
    LOCKED(&s->lock);
    if (!atomic_load(&s->quench) || s->quenched || s->ending)
        return false;
    struct iommu_unit *u = s->unit;
    LOCKED(&u->lock);
    if (!u->wedged) {
        if (!u->ops->reserve(u->self, s->sid_count + 1))
            return true;
        for (uint32_t i = 0; i < s->sid_count; i++)
            u->ops->set(u->self, s->sids[i], nullptr);
        (void)u->ops->flush(u->self);
    }
    s->quenched = true;
    return false;
}

static enum job_result stream_step(struct work_node *n)
{
    struct stream *s = CONTAINER_OF(n, struct stream, job);
    bool ending;
    {
        LOCKED(&s->lock);
        ending = s->ending; // then the destructor does the rest
    }
    if (!ending) {
        bool more = cut_off(s);
        more = unwind(s) || more;
        if (more)
            return JOB_AGAIN;
    }
    LOCKED(&s->lock);
    if (s->ending) { // still marked queued: it is the destructor's now
        s->owns_job = true;
        wake_end(s);
        return JOB_PARKED;
    }
    atomic_store(&s->job_queued, false);
    // What came meanwhile, and found the job still queued.
    if ((!list_empty(&s->unwinding) || (atomic_load(&s->quench) && !s->quenched)) &&
        !atomic_exchange(&s->job_queued, true))
        return JOB_AGAIN;
    return JOB_PARKED;
}

// ---- streams ----

static void forget(struct stream *s, bool release);

uint32_t stream_new(struct account *payer, struct lease *l, const struct vx_dma_identity *id,
                    struct stream **out)
{
    // The lease checks the form too.
    if (id->type < 1 || id->type > 3)
        return VX_INVALID;
    if (!lease_holds_identity(l, id))
        return VX_NO_RIGHTS;
    struct object *o;
    uint32_t status = object_new(VX_KIND_STREAM, payer, &o);
    if (status != VX_OK)
        return status;
    struct stream *s = (struct stream *)o;
    s->lock = (struct lock)LOCK_INIT(RANK_STREAM);
    list_init(&s->records);
    list_init(&s->unwinding);
    s->job.step = stream_step;
    s->claim = IOMMU_CLAIMS;
    s->pci = id->type == 1;
    s->segment = s->pci ? id->requester >> 16 : 0;
    status = claim_identity(s, id);
    if (status == VX_OK) {
        struct iommu_unit *u = s->unit;
        s->base = u ? LOWEST : 0;
        s->end = u ? UINT64_C(1) << 39 : UINT64_MAX;
        s->coherent = u ? u->coherent : machine_dma_coherent();
        if (u) {
            for (uint32_t i = 0; status == VX_OK && u->ops->prepare && i < s->sid_count; i++)
                status = u->ops->prepare(u->self, s->sids[i]);
            if (status == VX_OK) {
                LOCKED(&s->lock);
                status = u->ops->domain_new(u->self, payer, &s->domain);
                if (status == VX_OK && u->ops->claim)
                    status = u->ops->claim(u->self, s->domain, s->sids, s->sid_count);
                if (status == VX_OK && doorbell)
                    status = u->ops->map(u->self, s->domain, doorbell, &doorbell, 1,
                                         IOMMU_WRITE | IOMMU_DEVICE);
            }
            if (status == VX_OK) {
                LOCKED(&u->lock);
                if (u->wedged) {
                    status = VX_UNSUPPORTED;
                } else if (!u->ops->reserve(u->self, s->sid_count + 1)) {
                    status = STREAM_WAIT;
                } else {
                    for (uint32_t i = 0; i < s->sid_count; i++)
                        u->ops->set(u->self, s->sids[i], s->domain);
                    (void)u->ops->flush(u->self);
                    s->routed = true;
                }
            }
        }
    }
    // Last: a sever ends the stream as soon as it is linked.
    if (status == VX_OK)
        status = lease_attach(l, &s->held, o);
    if (status != VX_OK) {
        s->destroyed = true;
        // Nothing points at it and nothing is attached: the identity is free
        // again at once. A routed one is cut off first, by the destructor.
        if (!s->routed && s->claim < IOMMU_CLAIMS) {
            forget(s, true);
            s->claim = IOMMU_CLAIMS;
        }
        object_drop(o); // its destructor gives back the rest
        return status;
    }
    *out = s;
    return VX_OK;
}

void stream_destroy(struct stream *s)
{
    {
        LOCKED(&s->lock);
        s->destroyed = true;
    }
    object_end(&s->object);
}

bool stream_gone(const struct stream *s)
{
    return atomic_load(&s->done);
}

void stream_info(struct stream *s, uint64_t *a, uint64_t *b)
{
    *a = (s->unit ? 1u : 0) | (s->coherent ? 2u : 0);
    *b = s->unit ? s->unit->index : UINT64_MAX;
}

bool stream_reaches(struct stream *s, uint64_t base, uint64_t length)
{
    // Behind a unit the device is given addresses within its reach.
    if (s->unit)
        return true;
    LOCKED(&s->lock);
    return base >= s->base && base + length <= s->end;
}

uint32_t stream_reach(struct stream *s, uint64_t base, uint64_t length)
{
    if (!length || base + length < base || base % PAGE_SIZE || length % PAGE_SIZE)
        return VX_INVALID;
    LOCKED(&s->lock);
    if (!list_empty(&s->records))
        return VX_BUSY;
    uint64_t from = base > s->base ? base : s->base;
    uint64_t to = base + length < s->end ? base + length : s->end;
    if (from >= to)
        return VX_INVALID;
    s->base = from;
    s->end = to;
    return VX_OK;
}

// Under the stream's lock: the lowest device address for `bytes` and the guard
// page after them, clear of the records and the bridge windows. 0 if none.
static uint64_t address_for(const struct stream *s, uint64_t bytes, struct list_node **before)
{
    uint64_t at = s->base > LOWEST ? s->base : LOWEST;
    for (;;) {
        const struct list_node *n = s->records.next;
        uint64_t from = at;
        for (; n != &s->records; n = n->next) {
            const struct attachment *r = CONTAINER_OF(n, struct attachment, link);
            uint64_t end = r->iova + (r->pages + 1) * PAGE_SIZE;
            if (from + bytes + PAGE_SIZE <= r->iova)
                break;
            if (end > from)
                from = end;
        }
        if (from + bytes < from || from + bytes > s->end)
            return 0;
        uint64_t past = 0;
        if (doorbell && from < doorbell + PAGE_SIZE && doorbell < from + bytes)
            past = doorbell + PAGE_SIZE;
        for (uint32_t i = 0; !past && s->unit && i < s->unit->reserved_count; i++) {
            const struct vx_range *x = &s->unit->reserved[i];
            if (from < x->base + x->length && x->base < from + bytes)
                past = x->base + x->length;
        }
        if (!past && s->pci) {
            LOCKED(&registry);
            const struct segment *g = segment_of(s->segment);
            for (uint32_t i = 0; g && i < g->n; i++) {
                const struct vx_range *x = &g->excluded[i];
                if (from < x->base + x->length && x->base < from + bytes)
                    past = x->base + x->length;
            }
        }
        if (!past) {
            *before = (struct list_node *)n;
            return from;
        }
        at = (past + PAGE_SIZE - 1) & ~(uint64_t)(PAGE_SIZE - 1);
        if (at < past)
            return 0;
    }
}

// Under the stream's lock. The record is linked and holds m.
static uint32_t record_new(struct stream *s, struct memory *m, uint64_t offset, uint64_t pages,
                           uint32_t direction, struct account *payer, struct attachment **out)
{
    if (s->ending)
        return VX_REVOKED;
    if (!s->account) {
        uint32_t status = account_charge(payer, STANDING);
        if (status != VX_OK)
            return status;
        s->account = payer;
    }
    uint32_t status = account_charge(s->account, sizeof(struct attachment) + PAGE_SIZE);
    if (status != VX_OK)
        return status;
    struct attachment *r = slab_alloc(&records);
    uint64_t frames = r ? frame_alloc(0) : 0;
    uint64_t iova = 0;
    struct list_node *before = &s->records;
    status = frames ? VX_OK : VX_NO_MEMORY;
    if (status == VX_OK && s->unit && !(iova = address_for(s, pages * PAGE_SIZE, &before)))
        status = VX_NO_MEMORY;
    if (status == VX_OK) {
        LOCKED(&m->lock);
        if (offset > m->pages || pages > m->pages - offset || !object_hold(&m->object))
            status = VX_INVALID;
        else
            m->attached++;
    }
    if (status != VX_OK) {
        if (frames)
            frame_free(frames, 0);
        if (r)
            slab_free(&records, r);
        account_uncharge(s->account, sizeof(struct attachment) + PAGE_SIZE);
        return status;
    }
    *r = (struct attachment){.stream = s,
                             .unit = s->unit,
                             .account = s->account,
                             .memory = m,
                             .offset = offset,
                             .pages = pages,
                             .iova = iova,
                             .frames = frames,
                             .direction = direction,
                             .state = RECORD_FILLING};
    atomic_store(&r->refs, 2); // the list's and the caller's
    list_insert_before(before, &r->link);
    s->calls++;
    *out = r;
    return VX_OK;
}

uint32_t stream_attach_begin(struct stream *s, struct memory *m, uint64_t offset, uint64_t pages,
                             uint32_t direction, struct account *payer, struct attachment **out)
{
    if (!direction || direction > 3 || !pages || pages > STREAM_PAGES ||
        m->flags & (MEMORY_FIXED | MEMORY_WINDOW))
        return VX_INVALID;
    if (atomic_load(&warm))
        return VX_BUSY;
    LOCKED(&s->lock);
    return record_new(s, m, offset, pages, direction, payer, out);
}

// Under r->memory->lock, which is released on WAIT_BLOCKED.
static uint32_t take_page(struct attachment *r, uint64_t n, uint64_t *pa)
{
    struct memory *m = r->memory;
    if (n >= m->pages)
        return VX_INVALID;
    if (m->flags & VX_MEM_PAGED) {
        uint64_t *slot;
        memory_slot(m, n, false, &slot);
        if (!slot || !(*slot & SLOT_PRESENT))
            return VX_INVALID;
    }
    bool write = r->direction & 2;
    uint32_t status = memory_resolve(m, n, write, PAGE_CALL, pa);
    if (status == MEMORY_FAILED)
        return VX_INVALID;
    return status;
}

uint32_t stream_attach_take(struct attachment *r, uint64_t upto)
{
    const struct stream *s = r->stream;
    while (r->got < upto) {
        struct memory *m = r->memory;
        uint64_t pa;
        lock_acquire(&m->lock);
        uint32_t status = take_page(r, r->offset + r->got, &pa);
        if (status == WAIT_BLOCKED) // which released the lock
            return status;
        if (status == VX_OK && s->unit && pa >> s->unit->bits)
            status = VX_INVALID;
        if (status == VX_OK && !s->unit && (pa < s->base || pa + PAGE_SIZE - 1 >= s->end))
            status = VX_INVALID;
        if (status == VX_OK) {
            frame_pin(pa);
            // It may be written: publish it again before it runs.
            if (r->direction & 2)
                atomic_store(&frame_of(pa)->published, 0);
            frames_of(r)[r->got++] = pa;
        }
        lock_release(&m->lock);
        if (status != VX_OK)
            return status;
    }
    return VX_OK;
}

uint32_t stream_attach_map(struct attachment *r)
{
    struct stream *s = r->stream;
    LOCKED(&s->lock);
    if (s->ending)
        return VX_REVOKED;
    if (!s->unit || r->got == r->mapped)
        return VX_OK;
    uint32_t flags = (r->direction & 2 ? IOMMU_WRITE : 0) |
                     (r->memory->flags & VX_MEM_UNCACHED ? IOMMU_UNCACHED : 0);
    uint32_t status =
        s->unit->ops->map(s->unit->self, s->domain, r->iova + r->mapped * PAGE_SIZE,
                          frames_of(r) + r->mapped, (uint32_t)(r->got - r->mapped), flags);
    if (status == VX_OK)
        r->mapped = r->got;
    return status;
}

bool stream_confined(const struct attachment *r)
{
    return r->unit;
}

uint64_t stream_attach_address(const struct attachment *r, uint64_t i)
{
    return r->unit ? r->iova : frames_of(r)[i];
}

void stream_attach_commit(struct attachment *r)
{
    struct stream *s = r->stream;
    {
        LOCKED(&s->lock);
        r->state = RECORD_ATTACHED;
        s->calls--;
        wake_end(s);
    }
    unref(r);
}

void stream_attach_abort(struct attachment *r)
{
    struct stream *s = r->stream;
    {
        LOCKED(&s->lock);
        r->state = RECORD_DETACHING;
        list_insert_before(&s->unwinding, &r->queued);
        s->calls--;
        if (s->ending)
            wake_end(s); // which finishes every record itself
        else
            kick(s);
    }
    unref(r);
}

uint32_t stream_detach_begin(struct stream *s, uint64_t address, uint64_t pages,
                             struct attachment **out)
{
    LOCKED(&s->lock);
    if (s->ending)
        return VX_REVOKED;
    for (struct list_node *n = s->records.next; n != &s->records; n = n->next) {
        struct attachment *r = CONTAINER_OF(n, struct attachment, link);
        if (r->state != RECORD_ATTACHED || r->pages != pages ||
            stream_attach_address(r, 0) != address)
            continue;
        r->state = RECORD_DETACHING;
        atomic_fetch_add(&r->refs, 1);
        list_insert_before(&s->unwinding, &r->queued);
        kick(s);
        *out = r;
        return VX_OK;
    }
    return VX_INVALID;
}

uint32_t stream_detach_wait(struct attachment *r)
{
    bool wedged = false;
    if (!atomic_load(&r->gone) && r->unit) {
        LOCKED(&r->unit->lock);
        wedged = r->unit->wedged;
    }
    if (!atomic_load(&r->gone) && !wedged)
        return STREAM_WAIT;
    unref(r);
    return wedged ? VX_TIMED_OUT : VX_OK;
}

void stream_detach_abort(struct attachment *r)
{
    unref(r); // it completes by itself
}

// ---- faults ----

// Under the unit's lock.
static void record_fault(struct stream *s, uint64_t address, uint32_t direction, uint32_t kind)
{
    if (s->fault_count) {
        uint32_t last = (s->fault_first + s->fault_count - 1) % STREAM_FAULTS;
        struct vx_stream_fault *f = &s->fault[last];
        if (f->address == address && f->direction == direction && f->kind == kind) {
            f->count++;
            return;
        }
    }
    if (s->fault_count == STREAM_FAULTS) { // the oldest goes
        s->fault_first = (s->fault_first + 1) % STREAM_FAULTS;
        s->fault_count--;
    }
    uint32_t at = (s->fault_first + s->fault_count++) % STREAM_FAULTS;
    s->fault[at] = (struct vx_stream_fault){address, direction, kind, 1};
}

void iommu_fault(struct iommu_unit *u, uint32_t sid, uint64_t address, uint32_t direction,
                 uint32_t kind, uint64_t now)
{
    // The unit's lock keeps the stream found from being freed (stream end).
    LOCKED(&u->lock);
    struct stream *s = nullptr;
    {
        LOCKED(&registry);
        for (unsigned i = 0; !s && i < IOMMU_CLAIMS; i++)
            for (uint32_t k = 0; claims[i].used && claims[i].unit == u && k < claims[i].sid_count;
                 k++)
                if (claims[i].sids[k] == sid)
                    s = claims[i].stream;
    }
    if (!s)
        return;
    record_fault(s, address, direction, kind);
    if (now - s->window_start >= SECOND) {
        s->window_start = now;
        s->window_faults = 0;
    }
    if (++s->window_faults == QUENCH_FAULTS && !atomic_load(&s->quench)) {
        record_fault(s, 0, 0, 6);
        atomic_store(&s->quench, true);
        kick(s);
    }
    for (unsigned i = 0; s->signals && i < VX_BINDINGS_MAX; i++)
        if (s->signals->slot[i].bits)
            binding_fire(&s->signals->slot[i]);
}

static struct lock *fault_lock(struct stream *s)
{
    return s->unit ? &s->unit->lock : &s->lock;
}

uint32_t stream_faults(struct stream *s, struct vx_stream_fault *out, uint32_t max)
{
    // The unit's interrupt may not have been taken yet: what it has queued is
    // read here, so that a driver that has seen a DMA finish finds the record of
    // its fault, and does not meet it later with other requests at the device.
    if (s->unit && s->unit->ops->drain)
        s->unit->ops->drain(s->unit->self);
    LOCKED(fault_lock(s));
    uint32_t n = 0;
    for (; n < max && s->fault_count; n++, s->fault_count--) {
        out[n] = s->fault[s->fault_first];
        s->fault_first = (s->fault_first + 1) % STREAM_FAULTS;
    }
    return n;
}

uint32_t stream_notify(struct stream *s, struct weak signal, uint64_t bits)
{
    struct lock *lock = fault_lock(s);
    lock_acquire(lock);
    bool have = s->signals;
    lock_release(lock);
    if (!have) {
        uint32_t status = account_charge(s->object.payer, sizeof(struct bindings));
        if (status != VX_OK)
            return status;
        struct bindings *t = bindings_alloc();
        if (!t) {
            account_uncharge(s->object.payer, sizeof *t);
            return VX_NO_MEMORY;
        }
        bindings_init(t, lock, s->object.payer);
        lock_acquire(lock);
        bool won = !s->signals;
        if (won)
            s->signals = t;
        lock_release(lock);
        if (!won)
            bindings_free(t);
    }
    LOCKED(lock);
    struct binding *b;
    uint32_t status = bindings_set(s->signals, signal, bits, &b);
    // What is waiting to be read raises at once.
    if (status == VX_OK && b && s->fault_count)
        binding_fire(b);
    return status;
}

// ---- the end ----

// Under the unit's lock is where the claim goes, so that a fault finds the
// stream whole or not at all.
static void forget(struct stream *s, bool release)
{
    struct iommu_unit *u = s->unit;
    if (u)
        lock_acquire(&u->lock);
    if (release) {
        release_claim(s);
    } else {
        LOCKED(&registry);
        claims[s->claim].stream = nullptr; // the identity stays busy for ever
    }
    if (u)
        lock_release(&u->lock);
}

// Under the unit's lock: none of the stream's records stays on its list.
static void withdraw(struct stream *s)
{
    for (struct list_node *n = s->records.next; n != &s->records; n = n->next) {
        struct attachment *r = CONTAINER_OF(n, struct attachment, link);
        if (r->state == RECORD_PENDING && !list_empty(&r->queued) && !s->unit->wedged) {
            list_remove(&r->queued);
            list_init(&r->queued);
        }
    }
}

enum end_phase : uint32_t {
    END_CALLS,
    END_CUT,
    END_SYNC,
    END_RECORDS,
    END_LAST,   // everything given back
    END_ORPHAN, // the pages stay pinned and the identity busy, for ever
};

static enum job_result ended(struct stream *s)
{
    bool release = s->phase == END_LAST;
    if (s->claim < IOMMU_CLAIMS) {
        forget(s, release);
        s->claim = IOMMU_CLAIMS;
    }
    if (release && s->domain)
        s->unit->ops->domain_free(s->unit->self, s->domain);
    if (release && s->account)
        account_uncharge(s->account, STANDING);
    struct bindings *t = nullptr;
    if (s->signals) {
        LOCKED(fault_lock(s));
        if (bindings_release(s->signals))
            t = s->signals;
    }
    if (t)
        bindings_free(t);
    atomic_store(&s->done, true);
    lease_detach(&s->held);
    return JOB_DESTROYED;
}

static enum job_result end_as(struct stream *s, enum end_phase phase)
{
    s->phase = phase;
    return JOB_AGAIN;
}

// Cut off from the device, invalidated, synced; only then are pages unpinned.
static enum job_result destroy_stream(struct object *o)
{
    struct stream *s = (struct stream *)o;
    struct iommu_unit *u = s->unit;
    if (s->phase == END_CALLS) {
        LOCKED(&s->lock);
        s->ending = true;
        // Attaches see it and let go; a queued job hands itself over.
        if (!s->owns_job && !atomic_exchange(&s->job_queued, true))
            s->owns_job = true;
        if (s->calls || !s->owns_job) {
            s->parked = true;
            return JOB_PARKED;
        }
        s->phase = END_CUT;
        return JOB_AGAIN;
    }
    if (s->phase == END_CUT) {
        if (!u) {
            // Nothing stops the device: only its holder's word frees the pages.
            bool keep = !s->destroyed && !list_empty(&s->records);
            s->phase = keep ? END_ORPHAN : END_RECORDS;
        } else if (!s->routed) {
            s->phase = END_RECORDS;
        } else {
            LOCKED(&s->lock);
            LOCKED(&u->lock);
            if (u->wedged) {
                s->phase = END_SYNC; // which finds it so
                return JOB_AGAIN;
            }
            if (!u->ops->reserve(u->self, s->sid_count + 2))
                return JOB_AGAIN;
            for (uint32_t i = 0; i < s->sid_count; i++)
                u->ops->set(u->self, s->sids[i], nullptr);
            u->ops->invalidate(u->self, s->domain);
            s->seq = u->ops->flush(u->self);
            s->phase = END_SYNC;
        }
        return JOB_AGAIN;
    }
    if (s->phase == END_SYNC) {
        enum iommu_sync done;
        {
            LOCKED(&u->lock);
            done = u->wedged ? IOMMU_WEDGED : u->ops->flushed(u->self, s->seq);
            if (done == IOMMU_WEDGED)
                wedge(u);
        }
        if (done == IOMMU_PENDING)
            return JOB_AGAIN;
        if (done == IOMMU_WEDGED)
            return end_as(s, END_ORPHAN);
        {
            LOCKED(&s->lock);
            LOCKED(&u->lock);
            withdraw(s);
        }
        s->phase = END_RECORDS;
        return JOB_AGAIN;
    }
    // The unit's job, on another core, may still hold some: they are its to
    // finish, and it is in the stream until it has.
    if (atomic_load(&s->finishing))
        return JOB_AGAIN;
    if (s->phase == END_LAST || s->phase == END_ORPHAN)
        return ended(s);
    struct attachment *r = nullptr;
    {
        LOCKED(&s->lock);
        if (!list_empty(&s->records)) {
            r = CONTAINER_OF(s->records.next, struct attachment, link);
            r->state = RECORD_FINISHING;
        }
    }
    if (r) {
        finish(s, r);
        return JOB_AGAIN;
    }
    return end_as(s, END_LAST);
}

static const struct kind_ops stream_ops = {
    .size = sizeof(struct stream), .queue = QUEUE_NOTIFY, .step = destroy_stream};

void stream_register(void)
{
    object_register(VX_KIND_STREAM, &stream_ops);
}

uint32_t iommu_warm_begin(void)
{
    LOCKED(&registry);
    for (uint32_t i = 0; i < IOMMU_CLAIMS; i++) {
        if (claims[i].used && (!claims[i].stream || !claims[i].unit))
            return VX_BUSY;
    }
    // Read without the unit's lock: wedged only ever goes from false to true,
    // and one that does so after this fails its stop, which resets the machine.
    for (uint32_t i = 0; i < unit_count; i++) {
        if (units[i].wedged)
            return VX_BUSY;
    }
    atomic_store(&warm, true);
    return VX_OK;
}

void iommu_warm_resume(void)
{
    atomic_store(&warm, false);
}

void iommu_reset(void)
{
    memset(claims, 0, sizeof claims);
    atomic_store(&warm, false);
    memset(units, 0, sizeof units);
    unit_count = pci_route_count = named_route_count = segment_count = 0;
    rest = nullptr;
    doorbell = 0;
    slab_reset(&records);
}
