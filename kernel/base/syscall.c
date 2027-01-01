// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/heartbeat.h>
#include <kbase/counter.h>
#include <kbase/debug.h>
#include <kbase/fault.h>
#include <kbase/ipc.h>
#include <kbase/klogring.h>
#include <kbase/lease.h>
#include <kbase/line.h>
#include <kbase/ports.h>
#include <kbase/iommu.h>
#include <kbase/pager.h>
#include <kbase/quiesce.h>
#include <kbase/random.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/trace.h>
#include <kbase/trap.h>
#include <kbase/waitset.h>
#include <kbase/window.h>
#include <rt/string.h>

void (*fault_report)(uint64_t thread, uint32_t kind, uint64_t va, uint64_t pc);

// ---- the table: what the common entry checks before an operation ----

enum arg_form : uint8_t {
    ARG_NONE,
    ARG_HANDLE,
    ARG_OPTIONAL,
    ARG_SOURCE, // a Wait_Set source of any kind that may be one, or 0
};

struct arg {
    enum arg_form form;
    bool any; // of any kind, with right[0]
    uint16_t kind[2];
    uint32_t right[2];
};

#define VX_R_0 0u
#define NONE {ARG_NONE, false, {0}, {0}}
#define ANY(r)                                                                                     \
    {                                                                                              \
        ARG_HANDLE, true, {0},                                                                     \
        {                                                                                          \
            VX_R_##r                                                                               \
        }                                                                                          \
    }
#define H1(k, r)                                                                                   \
    {                                                                                              \
        ARG_HANDLE, false, {VX_KIND_##k},                                                          \
        {                                                                                          \
            VX_R_##r                                                                               \
        }                                                                                          \
    }
#define H2(k, r, k2, r2)                                                                           \
    {                                                                                              \
        ARG_HANDLE, false, {VX_KIND_##k, VX_KIND_##k2},                                            \
        {                                                                                          \
            VX_R_##r, VX_R_##r2                                                                    \
        }                                                                                          \
    }
#define O1(k, r)                                                                                   \
    {                                                                                              \
        ARG_OPTIONAL, false, {VX_KIND_##k},                                                        \
        {                                                                                          \
            VX_R_##r                                                                               \
        }                                                                                          \
    }
#define O2(k, r, k2, r2)                                                                           \
    {                                                                                              \
        ARG_OPTIONAL, false, {VX_KIND_##k, VX_KIND_##k2},                                          \
        {                                                                                          \
            VX_R_##r, VX_R_##r2                                                                    \
        }                                                                                          \
    }
#define SOURCE {ARG_SOURCE, false, {0}, {0}}

// What each kind of source needs, to be watched (M01-1 §3.4).
static const uint32_t source_right[VX_KIND_COUNT] = {
    [VX_KIND_SIGNAL] = VX_R_SIGNAL_WAIT,
    [VX_KIND_COUNTER] = VX_R_COUNTER_WAIT,
    [VX_KIND_ENDPOINT] = VX_R_ENDPOINT_REPLY,
    [VX_KIND_DOMAIN] = VX_R_INSPECT,
    [VX_KIND_THREAD] = VX_R_INSPECT,
    [VX_KIND_PENDING] = VX_R_INSPECT,
    [VX_KIND_LINE] = VX_R_MANAGE,
};

static const struct {
    struct arg arg[3];
} table[VX_OP_END] = {
#define VX_OP(number, name, milestone, a0, a1, a2) [number] = {{a0, a1, a2}},
#include <abi/abi.def>
#undef VX_OP
};

// ---- a call in progress ----

struct call {
    struct thread *thread;
    struct domain *domain;
    uint64_t a[6];
    struct pinned handle[3]; // as the table says
    uint64_t result[4];
    bool again; // more steps: run the instruction again
};

static struct domain *domain_of(struct call *c, unsigned i)
{
    return (struct domain *)c->handle[i].object;
}

// ---- handles ----

static uint32_t op_close(struct call *c)
{
    return handle_close(&c->domain->handles, c->a[0]);
}

static uint32_t op_attenuate(struct call *c)
{
    if (c->a[1] & ~(uint64_t)c->handle[0].rights)
        return VX_INVALID;
    return handle_attenuate(&c->domain->handles, c->a[0], (uint32_t)c->a[1]);
}

static uint32_t op_copy(struct call *c)
{
    if (c->a[1] & ~(uint64_t)c->handle[0].rights)
        return VX_INVALID;
    struct domain *to = c->handle[2].object ? domain_of(c, 2) : c->domain;
    if (!object_hold(c->handle[0].object))
        return VX_REVOKED;
    return handle_install(&to->handles, c->handle[0].object, (uint32_t)c->a[1], &c->result[0]);
}

static uint32_t op_info(struct call *c)
{
    struct object *o = c->handle[0].object;
    c->result[0] = c->handle[0].kind;
    c->result[1] = c->handle[0].rights;
    if (o->kind == VX_KIND_MEMORY) {
        struct memory *m = (struct memory *)o;
        LOCKED(&m->lock);
        c->result[2] = m->pages;
        c->result[3] = m->flags;
    } else if (o->kind == VX_KIND_STREAM) {
        stream_info((struct stream *)o, &c->result[2], &c->result[3]);
    } else if (o->kind == VX_KIND_DOMAIN) {
        c->result[2] = ((struct domain *)o)->id;
    } else if (o->kind == VX_KIND_THREAD) {
        c->result[2] = ((struct thread *)o)->id;
    }
    return VX_OK;
}

// Installs a new object's one ref for the caller.
static uint32_t give(struct call *c, struct object *o, uint32_t rights)
{
    return handle_install(&c->domain->handles, o, rights, &c->result[0]);
}

// ---- memory ----

static uint32_t memory_rights(uint32_t flags)
{
    uint32_t r = VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE;
    if (flags & VX_MEM_EXEC)
        r |= VX_R_MEMORY_MAP_EXEC;
    if (flags & VX_MEM_RESIZABLE)
        r |= VX_R_MEMORY_RESIZE;
    if (flags & VX_MEM_PAGED)
        r |= VX_R_MANAGE;
    return r;
}

// Fills one step of an eager memory. The call runs again until it is whole, and
// only then has a handle.
static uint32_t fill(struct call *c)
{
    struct op *op = &c->thread->op;
    bool done = false;
    uint32_t status = memory_fill(op->memory, &op->next, SPACE_STEP, &done);
    if (status == VX_OK && !done) {
        c->again = true;
        return VX_OK;
    }
    struct memory *m = op->memory;
    if (status == VX_OK && object_hold(&m->object))
        status = give(c, &m->object, memory_rights(m->flags));
    thread_release_op(c->thread);
    return status;
}

// One physical run a Stream's device can use (kernel §3.5). extra: the log2 of
// its alignment in bytes.
static uint32_t contiguous(struct call *c)
{
    uint64_t align = c->a[1], pages = c->a[2], flags = c->a[3], max = c->a[4];
    struct object *o = c->handle[0].object;
    if (!o || o->kind != VX_KIND_STREAM || align > 12 + FRAME_ORDER_MAX || max ||
        flags & ~(uint64_t)(VX_MEM_CONTIGUOUS | VX_MEM_EAGER | VX_MEM_UNCACHED))
        return VX_INVALID;
    struct stream *s = (struct stream *)o;
    if (stream_gone(s))
        return VX_REVOKED;
    struct memory *m;
    uint32_t status = memory_contiguous(c->domain->account, pages, (uint32_t)flags,
                                        align > 12 ? (unsigned)align - 12 : 0, &m);
    if (status != VX_OK)
        return status;
    uint64_t pa = 0;
    {
        LOCKED(&m->lock);
        status = memory_page(m, 0, false, &pa);
    }
    if (status == VX_OK && !stream_reaches(s, pa, pages * PAGE_SIZE))
        status = VX_NO_MEMORY;
    if (status != VX_OK) {
        object_drop(&m->object);
        return status;
    }
    return give(c, &m->object, memory_rights(m->flags));
}

static uint32_t op_mem_create(struct call *c)
{
    uint64_t extra = c->a[1], pages = c->a[2], flags = c->a[3], max = c->a[4];
    if (c->thread->op.number)
        return fill(c);
    if (flags > UINT32_MAX)
        return VX_INVALID;
    if (flags & VX_MEM_CONTIGUOUS)
        return contiguous(c);
    // A paged memory names its pager's endpoint and cookie; nothing else takes
    // either.
    bool paged = flags & VX_MEM_PAGED;
    struct object *pager = c->handle[0].object;
    if (paged ? !pager || pager->kind != VX_KIND_ENDPOINT : c->a[0] || extra)
        return VX_INVALID;
    if (flags & VX_MEM_EXEC && !(c->domain->authorities & VX_AUTH_MINT_EXEC))
        return VX_NO_RIGHTS;
    // What could never fit is refused before it takes what there is.
    if (flags & (VX_MEM_EAGER | VX_MEM_UNCACHED) &&
        pages > (account_limit(c->domain->account) - account_used(c->domain->account)) / PAGE_SIZE)
        return VX_BUDGET;
    struct memory *m;
    uint32_t status = memory_new(c->domain->account, pages, (uint32_t)flags, max, &m);
    if (status != VX_OK)
        return status;
    if (paged) {
        m->pager = object_weak(pager);
        m->cookie = extra;
    }
    if (!(m->flags & VX_MEM_EAGER))
        return give(c, &m->object, memory_rights(m->flags));
    c->thread->op = (struct op){.number = VX_OP_mem_create, .memory = m};
    memcpy(c->thread->op.arg, c->a, sizeof c->a);
    return fill(c);
}

static uint32_t op_mem_resize(struct call *c)
{
    struct memory *m = (struct memory *)c->handle[0].object;
    struct op *op = &c->thread->op;
    if (!op->number) {
        if (!object_hold(&m->object))
            return VX_REVOKED;
        op->number = VX_OP_mem_resize;
        op->memory = m;
        memcpy(op->arg, c->a, sizeof c->a);
    }
    bool done = false;
    uint32_t status = space_resize(op->memory, c->a[1], &op->resize, &done, &op->old_pages);
    if (status == WAIT_BLOCKED)
        return status; // another operation has the memory
    if (status == VX_OK && !done) {
        c->again = true;
        return VX_OK;
    }
    c->result[0] = op->old_pages;
    thread_release_op(c->thread);
    return status;
}

static uint32_t map_memory(struct call *c, struct memory *m)
{
    uint64_t offset = c->a[2], length = c->a[3], hint = c->a[4], access = c->a[5];
    if (!(access & VX_MAP_READ) || access & ~UINT64_C(7) ||
        (access & VX_MAP_WRITE && access & VX_MAP_EXEC))
        return VX_INVALID;
    uint32_t rights = c->handle[1].rights;
    unsigned ceiling = (rights & VX_R_MEMORY_MAP_READ ? VX_MAP_READ : 0) |
                       (rights & VX_R_MEMORY_MAP_WRITE ? VX_MAP_WRITE : 0) |
                       (rights & VX_R_MEMORY_MAP_EXEC ? VX_MAP_EXEC : 0);
    if (access & ~(uint64_t)ceiling)
        return VX_NO_RIGHTS;
    if (offset % PAGE_SIZE || length % PAGE_SIZE || !length)
        return VX_INVALID;
    return space_map(&domain_of(c, 0)->space, m, offset / PAGE_SIZE, length / PAGE_SIZE, hint,
                     (unsigned)access, ceiling, &c->result[0]);
}

// A window maps through its memory, which is held over the call: the walk that
// empties it may run meanwhile.
static uint32_t op_map(struct call *c)
{
    if (c->handle[1].kind != VX_KIND_WINDOW)
        return map_memory(c, (struct memory *)c->handle[1].object);
    struct memory *m = window_memory((struct window *)c->handle[1].object);
    if (!m)
        return VX_REVOKED;
    uint32_t status = map_memory(c, m);
    object_drop(&m->object);
    return status;
}

// unmap and protect: one step, then the call again with what is left.
static uint32_t ranged(struct call *c, bool protect)
{
    uint64_t va = c->a[1], length = c->a[2];
    if (length % PAGE_SIZE)
        return VX_INVALID;
    uint64_t pages = length / PAGE_SIZE;
    struct space *s = &domain_of(c, 0)->space;
    uint32_t status = protect ? space_protect(s, &va, &pages, c->a[3] > 7 ? 8u : (unsigned)c->a[3])
                              : space_unmap(s, &va, &pages);
    if (status == VX_OK && pages) {
        machine_reg_set_arg(&c->thread->regs, 1, va);
        machine_reg_set_arg(&c->thread->regs, 2, pages * PAGE_SIZE);
        c->again = true;
    }
    return status;
}

static uint32_t op_unmap(struct call *c)
{
    return ranged(c, false);
}

static uint32_t op_protect(struct call *c)
{
    return ranged(c, true);
}

// ---- the pager operations ----

// The steps of the claimed operation in thread->op.
static uint32_t pager_steps(struct call *c)
{
    struct op *op = &c->thread->op;
    bool done = false;
    uint32_t status = pager_step(c->thread, &done);
    if (status == VX_OK && !done) {
        c->again = true;
        return VX_OK;
    }
    c->result[0] = op->number == VX_OP_mem_dirty ? op->page.next : op->page.result;
    thread_release_op(c->thread);
    return status;
}

// A range of a pager operation: a page offset in bytes and a count of pages.
static uint32_t pager_range(uint64_t offset, uint64_t pages)
{
    if (offset % PAGE_SIZE || !pages)
        return VX_INVALID;
    return pages > VX_PAGES_PER_CALL ? VX_LIMIT : VX_OK;
}

// Claims the memory and checks the range against its size, which then holds.
// `source` is held for the call, and `out` pinned: both pass into thread->op.
static uint32_t pager_start(struct call *c, uint64_t pages, struct memory *source,
                            struct user_pins *out)
{
    struct memory *m = (struct memory *)c->handle[0].object;
    uint64_t first = c->a[1] / PAGE_SIZE;
    uint32_t number = (uint32_t)machine_reg_number(&c->thread->regs);
    if (!(m->flags & VX_MEM_PAGED))
        return VX_INVALID;
    if (!object_hold(&m->object))
        return VX_REVOKED;
    uint32_t status = memory_claim(m, number, PAGE_CALL);
    if (status == VX_OK) {
        LOCKED(&m->lock);
        if (first > m->pages || pages > m->pages - first) {
            memory_unclaim(m);
            status = VX_INVALID;
        }
    }
    if (status != VX_OK) {
        object_drop(&m->object);
        return status;
    }
    struct op *op = &c->thread->op;
    op->number = number;
    memcpy(op->arg, c->a, sizeof c->a);
    op->memory = m;
    op->page.claimed = true;
    op->page.source = source;
    if (out) {
        op->page.out = *out;
        *out = (struct user_pins){};
    }
    return VX_OK;
}

static uint32_t op_mem_supply(struct call *c)
{
    if (c->thread->op.number)
        return pager_steps(c);
    uint64_t from = c->a[3], pages = c->a[4];
    struct memory *source = (struct memory *)c->handle[2].object;
    uint32_t status = pager_range(c->a[1], pages);
    if (status == VX_OK && from % PAGE_SIZE)
        status = VX_INVALID;
    // Read through the direct map: nothing uncached, and frames of its own.
    if (status == VX_OK && source->flags & (VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS | MEMORY_FIXED))
        status = VX_INVALID;
    if (status == VX_OK) {
        LOCKED(&source->lock);
        uint64_t first = from / PAGE_SIZE;
        if (first > source->pages || pages > source->pages - first)
            status = VX_INVALID;
    }
    if (status == VX_OK && !object_hold(&source->object))
        status = VX_REVOKED;
    if (status != VX_OK)
        return status;
    status = pager_start(c, pages, source, nullptr);
    if (status != VX_OK) {
        object_drop(&source->object);
        return status;
    }
    return pager_steps(c);
}

static uint32_t op_mem_dirty(struct call *c)
{
    if (c->thread->op.number)
        return pager_steps(c);
    uint64_t pages = c->a[2], va = c->a[3];
    uint32_t status = pager_range(c->a[1], pages);
    if (status == VX_OK && va % 8)
        status = VX_INVALID;
    // The bitmap's pages before the memory is claimed: they may be its own, and
    // wanted from the pager.
    struct user_pins out = {};
    if (status == VX_OK)
        status = space_pin(&c->domain->space, va, (pages + 63) / 64 * 8, &out);
    if (status == VX_OK)
        status = pager_start(c, pages, nullptr, &out);
    space_unpin(&out);
    return status == VX_OK ? pager_steps(c) : status;
}

// mem_evict and mem_fail: a range and no more.
static uint32_t op_mem_ranged(struct call *c)
{
    if (c->thread->op.number)
        return pager_steps(c);
    uint32_t status = pager_range(c->a[1], c->a[2]);
    if (status == VX_OK)
        status = pager_start(c, c->a[2], nullptr, nullptr);
    return status == VX_OK ? pager_steps(c) : status;
}

// ---- domains ----

static uint32_t op_domain_create(struct call *c)
{
    uint64_t authorities = c->a[0], priority = c->a[1], pages = c->a[2];
    if (authorities & ~(uint64_t)c->domain->authorities)
        return VX_NO_RIGHTS;
    if (priority >= VX_PRIORITIES)
        return VX_INVALID;
    if (priority > c->domain->max_priority)
        return VX_NO_RIGHTS;
    if (pages > UINT64_MAX / PAGE_SIZE)
        return VX_BUDGET;
    struct domain *d;
    uint32_t status =
        domain_new(c->domain, (uint32_t)authorities, (uint32_t)priority, pages * PAGE_SIZE, &d);
    if (status != VX_OK)
        return status;
    status = give(c, &d->object,
                  VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL | VX_R_DOMAIN_MAP |
                      VX_R_DOMAIN_SPAWN);
    // Without its handle it would live on its own.
    if (status != VX_OK)
        domain_kill(d, VX_CAUSE_KILLED, VX_END_ABANDONED);
    return status;
}

static uint32_t op_domain_kill(struct call *c)
{
    domain_kill(domain_of(c, 0), VX_CAUSE_KILLED, c->a[1]);
    // The walk that would mark this thread is a queued job: it leaves now.
    if (domain_of(c, 0) == c->domain)
        sched_exit(c->a[1]);
    return VX_OK;
}

static uint32_t op_domain_info(struct call *c)
{
    struct domain_status s;
    domain_status(domain_of(c, 0), &s);
    c->result[0] = s.code;
    c->result[1] = s.cause;
    c->result[2] = s.cpu_ns;
    c->result[3] = s.pages;
    return VX_OK;
}

static uint32_t op_fault_bind(struct call *c)
{
    domain_fault_bind(domain_of(c, 0), (struct endpoint *)c->handle[1].object, c->a[2]);
    return VX_OK;
}

static uint32_t op_domain_watch(struct call *c)
{
    return domain_watch(domain_of(c, 0), (struct endpoint *)c->handle[1].object, c->a[2],
                        c->domain->account);
}

static uint32_t op_domain_exit(struct call *c)
{
    domain_kill(c->domain, VX_CAUSE_EXIT, c->a[0]);
    // It never returns, however long the walk's job takes to be run.
    sched_exit(c->a[0]);
    return VX_OK;
}

// ---- threads and scheduling ----

static bool user_address(uint64_t va)
{
    return va >= VX_USER_LOW && va < VX_USER_HIGH;
}

static uint32_t op_thread_create(struct call *c)
{
    struct domain *d = domain_of(c, 0);
    struct sched *s = (struct sched *)c->handle[1].object;
    uint64_t entry = c->a[2], sp = c->a[3], arg = c->a[4], tls = c->a[5];
    if (!user_address(entry) || !user_address(sp) || sp % 16 || (tls && !user_address(tls)))
        return VX_INVALID;
    struct thread *t;
    uint32_t status = thread_new(d, s, entry, sp, arg, tls, &t);
    if (status != VX_OK)
        return status;
    c->result[1] = t->id;
    status = give(c, &t->object,
                  VX_R_GRANT | VX_R_INSPECT | VX_R_DEBUG | VX_R_MANAGE | VX_R_THREAD_START);
    return status;
}

static uint32_t op_thread_start(struct call *c)
{
    return sched_start((struct thread *)c->handle[0].object) ? VX_OK : VX_BUSY;
}

// A step of the wake in thread->op; false if there is more.
static bool wake_step(struct call *c)
{
    if (addr_walk_step(&c->thread->op.walk))
        return true;
    c->again = true;
    return false;
}

static void keep(struct call *c)
{
    c->thread->op.number = (uint32_t)machine_reg_number(&c->thread->regs);
    memcpy(c->thread->op.arg, c->a, sizeof c->a);
}

static uint32_t op_thread_exit(struct call *c)
{
    uint64_t clear = c->a[1];
    struct op *op = &c->thread->op;
    if (!op->number && clear && clear % 4 == 0) {
        uint32_t zero = 0;
        // If writable: the word cleared, then every waiter on it woken.
        uint32_t status = space_copy_out(&c->domain->space, clear, &zero, sizeof zero);
        if (status == WAIT_BLOCKED)
            return status; // a paged hole: the exit runs again
        if (status == VX_OK &&
            addr_walk_start(&op->walk, &c->domain->space, clear, UINT64_MAX) == VX_OK)
            keep(c);
    }
    if (op->number) {
        if (!wake_step(c))
            return VX_OK;
        thread_release_op(c->thread);
    }
    sched_exit(c->a[0]);
    return VX_OK;
}

static uint32_t op_thread_self(struct call *c)
{
    c->result[0] = c->thread->id;
    return VX_OK;
}

static uint32_t op_thread_set_tls(struct call *c)
{
    if (c->a[0] && !user_address(c->a[0]))
        return VX_INVALID;
    c->thread->tls = c->a[0];
    machine_tls_load(c->a[0]);
    return VX_OK;
}

static uint32_t op_thread_info(struct call *c)
{
    struct thread *t = (struct thread *)c->handle[0].object;
    uint32_t state = atomic_load(&t->state);
    // The enums are one but for the debugger's hold, which user space sees as
    // blocked.
    c->result[0] = state == THREAD_STOPPED ? VX_THREAD_BLOCKED : state;
    c->result[1] = state == THREAD_EXITED ? t->exit_code : 0;
    c->result[2] = thread_cpu(t);
    c->result[3] = t->id;
    return VX_OK;
}

static uint32_t sched_arguments(struct call *c, uint64_t priority, uint64_t quantum,
                                uint64_t budget, uint64_t period)
{
    if (priority >= VX_PRIORITIES || quantum < 1000 || quantum > 100000)
        return VX_INVALID;
    if ((budget || period) &&
        (budget < 100 || budget > period || period < 1000 || period > UINT32_MAX))
        return VX_INVALID;
    return priority > c->domain->max_priority ? VX_NO_RIGHTS : VX_OK;
}

static uint32_t op_sched_create(struct call *c)
{
    uint64_t kind = c->a[0];
    if (kind != VX_SCHED_TIMESHARE && kind != VX_SCHED_FIXED)
        return VX_INVALID;
    uint32_t status = sched_arguments(c, c->a[1], c->a[2], c->a[3], c->a[4]);
    if (status != VX_OK)
        return status;
    struct sched *s;
    status = sched_new(c->domain->account, (uint32_t)kind, (uint32_t)c->a[1], (uint32_t)c->a[2],
                       (uint32_t)c->a[3], (uint32_t)c->a[4], &s);
    if (status != VX_OK)
        return status;
    return give(c, &s->object, VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_SCHED_BIND);
}

static uint32_t op_sched_configure(struct call *c)
{
    uint32_t status = sched_arguments(c, c->a[1], c->a[2], c->a[3], c->a[4]);
    if (status == VX_OK)
        sched_configure((struct sched *)c->handle[0].object, (uint32_t)c->a[1], (uint32_t)c->a[2],
                        (uint32_t)c->a[3], (uint32_t)c->a[4]);
    return status;
}

static uint32_t op_sched_info(struct call *c)
{
    struct sched *s = (struct sched *)c->handle[0].object;
    LOCKED(sched_lock_of(s));
    c->result[0] = (uint64_t)s->kind | (uint64_t)s->priority << 32;
    c->result[1] = s->quantum_ns / 1000;
    c->result[2] = s->budget_ns / 1000;
    c->result[3] = s->period_ns / 1000;
    return VX_OK;
}

static uint32_t op_sched_bind(struct call *c)
{
    return thread_bind((struct thread *)c->handle[0].object, (struct sched *)c->handle[1].object);
}

static uint32_t op_yield(struct call *c)
{
    (void)c;
    sched_give_way();
    return VX_OK;
}

static uint32_t op_thread_cancel(struct call *c)
{
    if (c->a[1] > 1)
        return VX_INVALID;
    thread_cancel((struct thread *)c->handle[0].object, c->a[1]);
    return VX_OK;
}

// ---- waiting ----

static uint32_t op_addr_wait(struct call *c)
{
    uint64_t va = c->a[0], expected = c->a[1], owner = c->a[4];
    if (va % 4 || expected > UINT32_MAX || owner == c->thread->id)
        return VX_INVALID;
    // An owner that has exited or is elsewhere donates nothing.
    uint32_t status = addr_wait(&c->domain->space, va, (uint32_t)expected, c->a[2], c->a[3], owner);
    if (status == WAIT_RESTART) {
        c->again = true;
        return VX_OK;
    }
    return status;
}

static uint32_t op_addr_wake(struct call *c)
{
    struct op *op = &c->thread->op;
    if (!op->number) {
        uint32_t status = addr_walk_start(&op->walk, &c->domain->space, c->a[0], c->a[1]);
        if (status != VX_OK)
            return status;
        keep(c);
    }
    if (wake_step(c)) {
        c->result[0] = op->walk.woken;
        thread_release_op(c->thread);
    }
    return VX_OK;
}

static uint32_t op_signal_create(struct call *c)
{
    struct signal *s;
    uint32_t status = signal_new(c->domain->account, &s);
    if (status != VX_OK)
        return status;
    return give(c, &s->object,
                VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_SIGNAL_RAISE | VX_R_SIGNAL_WAIT);
}

static uint32_t op_signal_raise(struct call *c)
{
    signal_raise((struct signal *)c->handle[0].object, c->a[1]);
    return VX_OK;
}

static uint32_t op_signal_wait(struct call *c)
{
    if (!c->a[1])
        return VX_INVALID;
    return signal_wait((struct signal *)c->handle[0].object, c->a[1], c->a[2], c->a[3],
                       &c->result[0]);
}

static uint32_t op_doorbell_create(struct call *c)
{
    uint64_t ring = c->a[1], gone = c->a[2];
    if (!ring || ring & gone)
        return VX_INVALID;
    // The slot first: a doorbell that is made has its handle, or its domain is
    // ending, so the gone bits are never raised by a call that failed.
    uint32_t slot, status = handle_reserve(&c->domain->handles, 1, &slot);
    if (status != VX_OK)
        return status;
    struct doorbell *d;
    status = doorbell_new(c->domain->account, (struct signal *)c->handle[0].object, ring, gone, &d);
    if (status != VX_OK) {
        handle_unreserve(&c->domain->handles, 1, &slot);
        return status;
    }
    return handle_fill(&c->domain->handles, slot, &d->object, VX_KIND_DOORBELL,
                       VX_R_GRANT | VX_R_INSPECT | VX_R_DOORBELL_RING, &c->result[0]);
}

static uint32_t op_doorbell_ring(struct call *c)
{
    struct doorbell *d = (struct doorbell *)c->handle[0].object;
    signal_raise(d->signal, d->ring);
    return VX_OK;
}

static uint32_t op_waitset_create(struct call *c)
{
    struct waitset *s;
    uint32_t status = waitset_new(c->domain->account, &s);
    if (status != VX_OK)
        return status;
    return give(c, &s->object, VX_R_INSPECT | VX_R_MANAGE | VX_R_WAITSET_WAIT);
}

static uint32_t op_waitset_watch(struct call *c)
{
    struct waitset *s = (struct waitset *)c->handle[0].object;
    struct object *source = c->handle[1].object;
    uint64_t mask = c->a[2], cookie = c->a[3], threshold = c->a[4];
    // A threshold is a counter's.
    if ((!source && mask) ||
        (threshold && (!mask || !source || c->handle[1].kind != VX_KIND_COUNTER)))
        return VX_INVALID;
    if (!source) {
        c->again = waitset_unwatch_cookie(s, cookie); // one a step
        return VX_OK;
    }
    if (!source_of(source->kind))
        return VX_UNSUPPORTED; // domains and the rest, with their objects
    return waitset_watch(s, source, mask, cookie, threshold);
}

static uint32_t op_waitset_wait(struct call *c)
{
    keep(c);
    c->thread->op.waiting = true;
    uint32_t status = waitset_wait((struct waitset *)c->handle[0].object, &c->domain->space,
                                   c->a[1], c->a[2], c->a[3], c->a[4], &c->result[0]);
    if (status != WAIT_BLOCKED)
        thread_release_op(c->thread);
    return status;
}

// ---- counters ----

static struct counter *counter_of(struct call *c)
{
    return (struct counter *)c->handle[0].object;
}

static uint32_t op_counter_create(struct call *c)
{
    struct counter *n;
    uint32_t status = counter_new(c->domain->account, c->a[0], &n);
    if (status != VX_OK)
        return status;
    return give(c, &n->object, VX_R_GRANT | VX_R_INSPECT | VX_R_COUNTER_SIGNAL | VX_R_COUNTER_WAIT);
}

static uint32_t op_counter_signal(struct call *c)
{
    if (c->a[2] > VX_COUNTER_GONE)
        return VX_INVALID;
    return counter_signal(counter_of(c), c->a[1], c->a[2]);
}

static uint32_t op_counter_wait(struct call *c)
{
    return counter_wait(counter_of(c), c->a[1], c->a[2], c->a[3], &c->result[0], &c->result[1]);
}

static uint32_t op_counter_page(struct call *c)
{
    struct memory *m = counter_of(c)->page;
    if (!object_hold(&m->object))
        return VX_REVOKED;
    return give(c, &m->object, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ);
}

// ---- bindings ----

static uint32_t lease_allows(struct call *c, uint32_t flag);

static uint32_t op_pressure_bind(struct call *c)
{
    if (c->handle[0].object) {
        uint32_t may = lease_allows(c, VX_LEASE_PRESSURE);
        if (may != VX_OK)
            return may;
        return pressure_machine_bind(object_weak(c->handle[1].object), c->a[2], c->a[3]);
    }
    return account_pressure_bind(c->domain->account, object_weak(c->handle[1].object), c->a[2],
                                 c->a[3]);
}

static uint32_t op_log_watch(struct call *c)
{
    if (!log_is(c->handle[0].object))
        return VX_INVALID;
    return log_watch(object_weak(c->handle[1].object), c->a[2]);
}

// ---- calls ----

static uint32_t op_endpoint_create(struct call *c)
{
    struct endpoint *e;
    uint32_t status = endpoint_new(c->domain->account, &e);
    if (status != VX_OK)
        return status;
    return give(c, &e->object,
                VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL | VX_R_ENDPOINT_REPLY);
}

static uint32_t op_badge_create(struct call *c)
{
    // The slot first: a badge that is made has its handle, or its domain is
    // ending, so no badge-gone comes of a call that failed.
    uint32_t slot, status = handle_reserve(&c->domain->handles, 1, &slot);
    if (status != VX_OK)
        return status;
    struct badge *b;
    status = badge_new(c->domain->account, (struct endpoint *)c->handle[0].object, c->a[1], &b);
    if (status != VX_OK) {
        handle_unreserve(&c->domain->handles, 1, &slot);
        return status;
    }
    return handle_fill(&c->domain->handles, slot, &b->object, VX_KIND_BADGE,
                       VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_BADGE_CALL, &c->result[0]);
}

static bool taken_apart(struct object *o)
{
    if (o->kind == VX_KIND_STREAM)
        return stream_gone((struct stream *)o);
    if (o->kind == VX_KIND_LINE)
        return atomic_load(&((struct line *)o)->detached);
    if (o->kind == VX_KIND_TRAP)
        return atomic_load(&((struct trap *)o)->ended);
    return atomic_load(&((struct window *)o)->unmapped);
}

// A window or a line is ended at once; the call waits until no space has an
// entry of the window, or the line is off its wire.
static uint32_t destroy_held(struct call *c)
{
    struct op *op = &c->thread->op;
    struct object *o = op->doomed;
    if (!o) {
        o = c->handle[0].object;
        if (!object_hold(o))
            return VX_REVOKED;
        keep(c);
        op->doomed = o;
        if (o->kind == VX_KIND_WINDOW)
            quiesce_remove((struct window *)o);
        if (o->kind == VX_KIND_STREAM)
            stream_destroy((struct stream *)o); // its holder's word for the device
        else
            object_end(o);
    }
    (void)object_work(8, 0);
    if (taken_apart(o))
        thread_release_op(c->thread);
    else
        c->again = true;
    return VX_OK;
}

static uint32_t op_destroy(struct call *c)
{
    if (c->thread->op.doomed || c->handle[0].object->kind == VX_KIND_WINDOW ||
        c->handle[0].object->kind == VX_KIND_LINE || c->handle[0].object->kind == VX_KIND_STREAM ||
        c->handle[0].object->kind == VX_KIND_TRAP)
        return destroy_held(c);
    if (c->handle[0].object->kind != VX_KIND_BADGE)
        return VX_UNSUPPORTED;
    badge_revoke((struct badge *)c->handle[0].object);
    return VX_OK;
}

// ---- leases ----

// Whether the lease of a call's first handle gives this right still.
static uint32_t lease_allows(struct call *c, uint32_t flag)
{
    struct lease *l = (struct lease *)c->handle[0].object;
    if (!lease_live(l))
        return VX_REVOKED;
    return l->flags & flag ? VX_OK : VX_NO_RIGHTS;
}

#define LEASE_RIGHTS (VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE)

static struct lease *lease_of(struct call *c)
{
    return (struct lease *)c->handle[0].object;
}

static uint32_t op_lease_root(struct call *c)
{
    if (!(c->domain->authorities & VX_AUTH_HARDWARE))
        return VX_NO_RIGHTS;
    struct lease *l;
    uint32_t status = lease_root(c->domain->account, &l);
    if (status != VX_OK)
        return status;
    c->result[1] = lease_rsdp();
    // Without DESTROY: the root is not ended.
    return give(c, &l->object, LEASE_RIGHTS);
}

// Fills the child's lists from user memory, each copied once.
static uint32_t lease_read(struct call *c, struct lease *l, const struct vx_lease_spec *spec)
{
    struct space *s = &c->domain->space;
    uint32_t status = lease_room(l);
    if (status == VX_OK && l->mmio_count)
        status =
            space_copy_in(s, l->lists->mmio, spec->mmio, l->mmio_count * sizeof l->lists->mmio[0]);
    if (status == VX_OK && l->port_count)
        status = space_copy_in(s, l->lists->ports, spec->ports,
                               l->port_count * sizeof l->lists->ports[0]);
    if (status == VX_OK && l->line_count)
        status = space_copy_in(s, l->lists->lines, spec->lines,
                               l->line_count * sizeof l->lists->lines[0]);
    if (status == VX_OK && l->identity_count)
        status = space_copy_in(s, l->identity, spec->identities,
                               l->identity_count * sizeof l->identity[0]);
    return status;
}

static uint32_t op_lease_derive(struct call *c)
{
    struct vx_lease_spec spec;
    uint32_t status = space_copy_in(&c->domain->space, &spec, c->a[1], sizeof spec);
    if (status != VX_OK)
        return status;
    if (spec.mmio_count > VX_LEASE_LIST_MAX || spec.port_count > VX_LEASE_LIST_MAX ||
        spec.line_count > VX_LEASE_LIST_MAX || spec.identity_count > VX_LEASE_LIST_MAX ||
        spec.reserved || spec.flags & ~(VX_LEASE_PRESSURE | VX_LEASE_TRACE))
        return VX_INVALID;
    struct lease *l;
    status = lease_new(c->domain->account, &l);
    if (status != VX_OK)
        return status;
    l->mmio_count = spec.mmio_count;
    l->port_count = spec.port_count;
    l->line_count = spec.line_count;
    l->identity_count = spec.identity_count;
    l->traps = spec.traps;
    l->flags = spec.flags;
    status = lease_read(c, l, &spec);
    if (status == VX_OK)
        status = lease_link(lease_of(c), l, spec.vectors);
    if (status != VX_OK) {
        object_drop(&l->object); // never linked: its destructor frees the lists
        return status;
    }
    return give(c, &l->object, LEASE_RIGHTS | VX_R_DESTROY);
}

// A call that waits for windows to be unmapped does that work itself, holding
// no lock: it does not wait for the next time this core schedules.
static void wait_for_work(struct call *c)
{
    (void)object_work(8, 0);
    c->again = true;
}

// Restarts until the subtree is clear.
static uint32_t op_lease_end(struct call *c)
{
    struct op *op = &c->thread->op;
    bool first = false, more = false;
    if (op->number) {
        more = lease_sever_step(lease_of(c));
    } else {
        if (c->a[1] > 1)
            return VX_INVALID;
        uint32_t status = lease_end_step(lease_of(c), c->a[1], &first, &more);
        if (status != VX_OK)
            return status;
    }
    if (more) {
        keep(c);
        wait_for_work(c);
    } else {
        thread_release_op(c->thread);
    }
    return VX_OK;
}

static uint32_t op_lease_done(struct call *c)
{
    struct op *op = &c->thread->op;
    if (!op->number) {
        uint32_t status = lease_done(lease_of(c));
        if (status != VX_OK)
            return status;
    }
    if (lease_sever_step(lease_of(c))) {
        keep(c);
        wait_for_work(c);
    } else {
        thread_release_op(c->thread);
    }
    return VX_OK;
}

static uint32_t op_lease_state(struct call *c)
{
    c->result[0] = lease_state_of(lease_of(c));
    return VX_OK;
}

static uint32_t op_window_create(struct call *c)
{
    uint64_t base = c->a[1], length = c->a[2], type = c->a[3];
    if (type > 3)
        return VX_INVALID;
    struct window *w;
    uint32_t rights = VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_MANAGE |
                      VX_R_WINDOW_MAP_READ | VX_R_WINDOW_MAP_WRITE;
    uint32_t status;
    if (c->handle[0].kind == VX_KIND_LEASE) {
        status = window_new(c->domain->account, lease_of(c), base, length, (uint32_t)type, &w);
    } else {
        // A part has at most what its parent's handle had.
        rights &= c->handle[0].rights | ~(VX_R_WINDOW_MAP_READ | VX_R_WINDOW_MAP_WRITE);
        status = window_divide(c->domain->account, (struct window *)c->handle[0].object, base,
                               length, (uint32_t)type, &w);
    }
    if (status != VX_OK)
        return status;
    if (w->read_only)
        rights &= ~(uint64_t)VX_R_WINDOW_MAP_WRITE;
    return give(c, &w->object, rights);
}

static uint32_t op_quiesce_register(struct call *c)
{
    struct vx_quiesce_op ops[VX_QUIESCE_OPS_MAX];
    if (c->a[2] > VX_QUIESCE_OPS_MAX)
        return VX_LIMIT;
    uint32_t status = space_copy_in(&c->domain->space, ops, c->a[1], c->a[2] * sizeof ops[0]);
    if (status != VX_OK)
        return status;
    return quiesce_register((struct window *)c->handle[0].object, ops, (uint32_t)c->a[2]);
}

static uint32_t op_trap_create(struct call *c)
{
    struct trap *t;
    uint32_t status = trap_new(c->domain->account, lease_of(c), c->a[1], &t);
    if (status != VX_OK)
        return status;
    return give(c, &t->object, VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_TRAP_INVOKE);
}

// trap, function, argument, length.
static uint32_t op_trap_call(struct call *c)
{
    const struct trap *t = (const struct trap *)c->handle[0].object;
    uint64_t function = c->a[1], va = c->a[2], length = c->a[3];
    if (function >= 32 || !(t->mask & 1u << function))
        return VX_NO_RIGHTS;
    uint32_t has = machine_trap_functions() | 1u << VX_TRAP_PROBE | 1u << VX_TRAP_SAMPLER;
    if (!(has & 1u << function))
        return VX_UNSUPPORTED;
    if (function == VX_TRAP_PROBE) {
        if (length != sizeof has)
            return VX_INVALID;
        return space_copy_out(&c->domain->space, va, &has, sizeof has);
    }
    if (function == VX_TRAP_RESET || function == VX_TRAP_POWER_OFF) {
        if (length)
            return VX_INVALID;
        machine_power_down(function == VX_TRAP_POWER_OFF);
        return VX_OK; // a host's: a machine does not come back
    }
    if (function == VX_TRAP_WARM_BOOT) {
        // The trap is not enough: a holder of the root lease makes its own.
        if (!(c->domain->authorities & VX_AUTH_WARM_BOOT))
            return VX_NO_RIGHTS;
        struct vx_warm_boot req;
        if (length != sizeof req)
            return VX_INVALID;
        uint32_t status = space_copy_in(&c->domain->space, &req, va, sizeof req);
        return status == VX_OK ? machine_warm_boot(c->domain, &req) : status;
    }
    if (function == VX_TRAP_SAMPLER) {
        uint32_t hz = 0;
        if (length != sizeof hz)
            return VX_INVALID;
        uint32_t status = space_copy_in(&c->domain->space, &hz, va, sizeof hz);
        if (status == VX_OK && hz > 20000)
            status = VX_INVALID;
        if (status == VX_OK && hz)
            status = trace_ensure(sched_cores());
        if (status == VX_OK)
            sched_sample(hz);
        return status;
    }
    return VX_UNSUPPORTED;
}

static uint32_t op_trace_rings(struct call *c)
{
    uint32_t may = lease_allows(c, VX_LEASE_TRACE);
    if (may != VX_OK)
        return may;
    struct memory *m;
    uint32_t status = trace_share(c->domain->account, sched_cores(), &m);
    if (status != VX_OK)
        return status;
    return give(c, &m->object, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ);
}

static uint32_t op_trace_mask(struct call *c)
{
    uint32_t may = lease_allows(c, VX_LEASE_TRACE);
    if (may != VX_OK)
        return may;
    uint32_t known = 0;
    for (unsigned k = TRACE_SWITCH; k <= TRACE_FAULT; k++)
        known |= 1u << k;
    if (c->a[1] & ~(uint64_t)known)
        return VX_INVALID;
    atomic_store(&trace_mask, (uint32_t)c->a[1]);
    return VX_OK;
}

static struct line *line_of(struct call *c)
{
    return (struct line *)c->handle[0].object;
}

static uint32_t op_line_wired(struct call *c)
{
    if (c->a[1] >= LINE_NUMBERS || c->a[2] > UINT32_MAX)
        return VX_INVALID;
    struct line *n;
    uint32_t status =
        line_new(c->domain->account, lease_of(c), (uint32_t)c->a[1], (uint32_t)c->a[2], &n);
    if (status != VX_OK)
        return status;
    return give(c, &n->object, VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_MANAGE);
}

static uint32_t op_line_message(struct call *c)
{
    if (c->a[1] > UINT32_C(0xffffff) || c->a[2] > 1 || !c->a[3] || c->a[3] > LINE_VECTORS)
        return VX_INVALID;
    struct vx_vector vectors[LINE_VECTORS];
    struct user_pins out;
    // Before anything is made.
    uint32_t status =
        space_pin(&c->domain->space, c->a[4], c->a[3] * sizeof(struct vx_vector), &out);
    if (status != VX_OK)
        return status;
    struct line *n;
    status = line_new_message(c->domain->account, lease_of(c), (uint32_t)c->a[1], c->a[2],
                              (uint32_t)c->a[3], vectors, &n);
    if (status == VX_OK) {
        space_pins_write(&out, 0, vectors, c->a[3] * sizeof vectors[0]);
        status = give(c, &n->object, VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_MANAGE);
    }
    space_unpin(&out);
    return status;
}

static uint32_t op_line_ack(struct call *c)
{
    return line_ack(line_of(c), c->a[1]);
}

static uint32_t op_line_info(struct call *c)
{
    struct vx_line_info info;
    line_info(line_of(c), &info);
    return space_copy_out(&c->domain->space, c->a[1], &info, sizeof info);
}

static uint32_t op_line_steer(struct call *c)
{
    if (c->a[1] > UINT32_MAX || c->a[2] > UINT32_MAX)
        return VX_INVALID;
    struct vx_vector v;
    uint32_t status = line_steer(line_of(c), (uint32_t)c->a[1], (uint32_t)c->a[2], &v);
    if (status != VX_OK)
        return status;
    return space_copy_out(&c->domain->space, c->a[3], &v, sizeof v);
}

static struct stream *stream_of(struct call *c)
{
    return (struct stream *)c->handle[0].object;
}

static uint32_t op_stream_create(struct call *c)
{
    struct vx_dma_identity id;
    uint32_t status = space_copy_in(&c->domain->space, &id, c->a[1], sizeof id);
    if (status != VX_OK)
        return status;
    struct stream *s;
    status = stream_new(c->domain->account, lease_of(c), &id, &s);
    if (status == STREAM_WAIT) { // the unit's command queue is full
        c->again = true;
        return VX_OK;
    }
    if (status != VX_OK)
        return status;
    return give(c, (struct object *)s, VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_MANAGE);
}

// A canceled attach detaches what it did, and a canceled detach goes on.
static bool canceled(struct call *c)
{
    return atomic_exchange(&c->thread->cancel, 0);
}

static uint32_t op_stream_attach(struct call *c)
{
    struct op *op = &c->thread->op;
    uint64_t offset = c->a[2], pages = c->a[3], direction = c->a[4], out = c->a[5];
    if (!op->attach) {
        if (direction < 1 || direction > 3)
            return VX_INVALID;
        uint32_t need = (direction & 1 ? VX_R_MEMORY_MAP_READ : 0) |
                        (direction & 2 ? VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE : 0);
        if (need & ~c->handle[1].rights)
            return VX_NO_RIGHTS;
        struct attachment *r;
        uint32_t status =
            stream_attach_begin(stream_of(c), (struct memory *)c->handle[1].object, offset, pages,
                                (uint32_t)direction, c->domain->account, &r);
        if (status != VX_OK)
            return status;
        keep(c);
        op->attach = r;
        op->next = 0;
        op->segments = 0;
    } else if (canceled(c)) {
        thread_release_op(c->thread);
        return VX_CANCELED;
    }
    struct attachment *r = op->attach;
    uint64_t upto = op->next + STREAM_STEP < pages ? op->next + STREAM_STEP : pages;
    uint32_t status = VX_OK;
    // A step's part of the output, before anything is mapped: unconfined, a
    // segment a page at most; behind a unit, the one, written at the end.
    bool confined = stream_confined(r);
    size_t first = op->segments && !confined ? op->segments - 1 : 0;
    size_t count = confined ? 1 : upto - op->next + (op->segments ? 1 : 0);
    status = space_pin(&c->domain->space, out + first * sizeof(struct vx_segment),
                       count * sizeof(struct vx_segment), &op->out);
    if (status == WAIT_BLOCKED)
        return status;
    if (status == VX_OK)
        status = stream_attach_take(r, upto);
    if (status == WAIT_BLOCKED) {
        space_unpin(&op->out);
        return status;
    }
    if (status == VX_OK)
        status = stream_attach_map(r);
    if (status != VX_OK) {
        thread_release_op(c->thread);
        return status;
    }
    if (!confined) {
        // Frames that follow one another are one segment: the last is written
        // again as it grows.
        for (uint64_t i = op->next; i < upto; i++) {
            uint64_t pa = stream_attach_address(r, i);
            if (op->segments && op->last.address + op->last.length == pa) {
                op->last.length += PAGE_SIZE;
            } else {
                op->last = (struct vx_segment){pa, PAGE_SIZE};
                op->segments++;
            }
            space_pins_write(&op->out, (op->segments - 1 - first) * sizeof op->last, &op->last,
                             sizeof op->last);
        }
    }
    op->next = upto;
    if (upto < pages) {
        space_unpin(&op->out);
        c->again = true;
        return VX_OK;
    }
    if (confined) {
        struct vx_segment g = {stream_attach_address(r, 0), pages * PAGE_SIZE};
        space_pins_write(&op->out, 0, &g, sizeof g);
        op->segments = 1;
    }
    c->result[0] = op->segments;
    stream_attach_commit(r);
    op->attach = nullptr;
    thread_release_op(c->thread);
    return VX_OK;
}

// Restarts until the unit can no longer reach the pages.
static uint32_t op_stream_detach(struct call *c)
{
    struct op *op = &c->thread->op;
    if (!op->detach) {
        struct attachment *r;
        uint32_t status = stream_detach_begin(stream_of(c), c->a[1], c->a[2], &r);
        if (status != VX_OK)
            return status;
        keep(c);
        op->detach = r;
    } else if (canceled(c)) {
        thread_release_op(c->thread);
        return VX_CANCELED;
    }
    (void)object_work(8, 0);
    uint32_t status = stream_detach_wait(op->detach);
    if (status == STREAM_WAIT) {
        c->again = true;
        return VX_OK;
    }
    op->detach = nullptr; // let go by the wait
    thread_release_op(c->thread);
    return status;
}

static uint32_t op_stream_reach(struct call *c)
{
    return stream_reach(stream_of(c), c->a[1], c->a[2]);
}

static uint32_t op_stream_notify(struct call *c)
{
    return stream_notify(stream_of(c), object_weak(c->handle[1].object), c->a[2]);
}

static uint32_t op_stream_faults(struct call *c)
{
    uint64_t max = c->a[2] < STREAM_FAULTS ? c->a[2] : STREAM_FAULTS;
    struct user_pins out;
    // Before anything is taken off the ring.
    uint32_t status =
        space_pin(&c->domain->space, c->a[1], max * sizeof(struct vx_stream_fault), &out);
    if (status != VX_OK)
        return status;
    struct vx_stream_fault found[STREAM_FAULTS];
    uint32_t n = stream_faults(stream_of(c), found, (uint32_t)max);
    space_pins_write(&out, 0, found, n * sizeof found[0]);
    space_unpin(&out);
    c->result[0] = n;
    return VX_OK;
}

static uint32_t op_stream_exclude(struct call *c)
{
    if (!lease_is_root(lease_of(c)))
        return VX_NO_RIGHTS;
    if (c->a[1] > UINT32_MAX || c->a[3] > IOMMU_EXCLUDED)
        return VX_INVALID;
    struct vx_range ranges[IOMMU_EXCLUDED];
    uint32_t status = space_copy_in(&c->domain->space, ranges, c->a[2], c->a[3] * sizeof ranges[0]);
    if (status != VX_OK)
        return status;
    return stream_exclude((uint32_t)c->a[1], ranges, (uint32_t)c->a[3]);
}

static uint32_t op_ports_grant(struct call *c)
{
    return ports_grant(c->domain->account, lease_of(c), domain_of(c, 1), c->a[2], c->a[3]);
}

static uint32_t op_lease_notify(struct call *c)
{
    return lease_notify(lease_of(c), object_weak(c->handle[1].object), c->a[2], c->a[3],
                        c->domain->account);
}

// A call in flight keeps its place in thread->op: it is never sent twice.
static uint32_t op_call(struct call *c)
{
    keep(c);
    c->thread->op.waiting = true;
    uint32_t status = ipc_send_wait(c->handle[0].object, c->a[1], c->a[2], c->a[3], c->a[4]);
    if (status != WAIT_BLOCKED)
        thread_release_op(c->thread);
    return status;
}

static uint32_t op_call_start(struct call *c)
{
    return ipc_call_start(c->handle[0].object, c->a[1], c->a[2], &c->result[0]);
}

static uint32_t op_call_result(struct call *c)
{
    return ipc_call_result((struct ipc_call *)c->handle[0].object, c->a[1]);
}

static uint32_t op_call_cancel(struct call *c)
{
    ipc_call_cancel((struct ipc_call *)c->handle[0].object);
    return VX_OK;
}

// The receive half of recv and reply_recv, whose arguments start at `first`.
static uint32_t receive(struct call *c, unsigned endpoint, unsigned first)
{
    keep(c);
    c->thread->op.waiting = true;
    uint32_t status = ipc_recv((struct endpoint *)c->handle[endpoint].object, c->a[first],
                               c->a[first + 1], c->a[first + 2]);
    if (status == WAIT_BLOCKED)
        return status;
    c->thread->op.waiting = false;
    if (status == WAIT_RESTART) {
        c->again = true;
        return VX_OK;
    }
    thread_release_op(c->thread);
    return status;
}

static uint32_t op_recv(struct call *c)
{
    return receive(c, 0, 1);
}

static uint32_t reply(struct call *c, bool then_recv)
{
    return ipc_reply((struct ipc_call *)c->handle[0].object, c->a[0], c->a[1], then_recv);
}

static uint32_t op_reply(struct call *c)
{
    return reply(c, false);
}

static uint32_t op_reply_recv(struct call *c)
{
    if (!c->thread->op.replied) {
        // What would fail the receive is found before the reply is given.
        uint32_t status = ipc_recv_buffer(c->a[3]);
        if (status == VX_OK)
            status = reply(c, true);
        if (status != VX_OK)
            return status;
        keep(c);
        c->thread->op.replied = true;
    }
    return receive(c, 2, 3);
}

// ---- debugger ----

static uint32_t op_debug_stop(struct call *c)
{
    // The slot first: a thread is not stopped by a call that then fails.
    uint32_t slot, status = handle_reserve(&c->domain->handles, 1, &slot);
    if (status != VX_OK)
        return status;
    struct stop *s;
    status = debug_stop_new(c->domain->account, (struct thread *)c->handle[0].object, &s);
    if (status != VX_OK) {
        handle_unreserve(&c->domain->handles, 1, &slot);
        return status;
    }
    // No rights: possession is the authority. A closed table resumes at once.
    return handle_fill(&c->domain->handles, slot, &s->object, VX_KIND_STOP, 0, &c->result[0]);
}

static struct stop *stop_of(struct call *c)
{
    return (struct stop *)c->handle[0].object;
}

static uint32_t op_debug_get_regs(struct call *c)
{
    alignas(8) uint8_t regs[VX_REGS_MAX];
    if (c->a[1] % 8)
        return VX_INVALID;
    uint32_t status = debug_get_regs(stop_of(c), regs);
    if (status != VX_OK)
        return status;
    return space_copy_out(&c->domain->space, c->a[1], regs, machine_regs_size());
}

static uint32_t op_debug_set_regs(struct call *c)
{
    alignas(8) uint8_t regs[VX_REGS_MAX];
    if (c->a[1] % 8)
        return VX_INVALID;
    uint32_t status = space_copy_in(&c->domain->space, regs, c->a[1], machine_regs_size());
    return status == VX_OK ? debug_set_regs(stop_of(c), regs) : status;
}

// The words go by way of the kernel: each side is checked against its own
// mappings, so the target's must allow what is done to it.
static uint32_t debug_memory(struct call *c, bool write)
{
    uint64_t address = c->a[1], buffer = c->a[2], words = c->a[3];
    if (words > VX_DEBUG_WORDS)
        return VX_INVALID;
    struct thread *t = stop_of(c)->thread;
    if (atomic_load(&t->state) == THREAD_EXITED)
        return VX_REVOKED;
    struct space *from = write ? &c->domain->space : &t->domain->space;
    struct space *to = write ? &t->domain->space : &c->domain->space;
    uint64_t data[VX_DEBUG_WORDS];
    uint32_t status = space_copy_in(from, data, write ? buffer : address, words * sizeof data[0]);
    if (status == VX_OK)
        status = space_copy_out(to, write ? address : buffer, data, words * sizeof data[0]);
    return status;
}

static uint32_t op_debug_read(struct call *c)
{
    return debug_memory(c, false);
}

static uint32_t op_debug_write(struct call *c)
{
    return debug_memory(c, true);
}

// ---- log and randomness ----

void (*syscall_logged)(const char *text, size_t length);

static uint32_t op_log_write(struct call *c)
{
    uint64_t severity = c->a[0], va = c->a[1], length = c->a[2];
    if (!(c->domain->authorities & VX_AUTH_LOG))
        return VX_NO_RIGHTS;
    if (severity > UINT8_MAX || length > VX_LOG_TEXT)
        return VX_INVALID;
    char text[VX_LOG_TEXT];
    uint32_t status = space_copy_in(&c->domain->space, text, va, length);
    if (status == VX_OK) {
        log_write((uint8_t)severity, (uint32_t)c->domain->id, text, length);
        if (syscall_logged)
            syscall_logged(text, length);
    }
    return status;
}

static uint32_t op_random_read(struct call *c)
{
    uint64_t va = c->a[0], length = c->a[1];
    if (length > VX_RANDOM_MAX)
        return VX_INVALID;
    if (!random_ready())
        return VX_WOULD_BLOCK; // waiting for a seed arrives with waits (M2)
    uint8_t bytes[VX_RANDOM_MAX];
    random_read(bytes, length);
    return space_copy_out(&c->domain->space, va, bytes, length);
}

static uint32_t op_random_add(struct call *c)
{
    uint64_t va = c->a[0], length = c->a[1];
    if (!(c->domain->authorities & VX_AUTH_HARDWARE))
        return VX_NO_RIGHTS;
    if (length > VX_RANDOM_MAX)
        return VX_INVALID;
    uint8_t bytes[VX_RANDOM_MAX];
    uint32_t status = space_copy_in(&c->domain->space, bytes, va, length);
    if (status == VX_OK)
        random_add(bytes, length, true);
    return status;
}

// ---- the watchdog ----

static uint32_t op_heartbeat(struct call *c)
{
    if (!(c->domain->authorities & VX_AUTH_HEARTBEAT))
        return VX_NO_RIGHTS;
    if (c->a[0] & ~(uint64_t)VX_HEARTBEAT_CONFIRM)
        return VX_INVALID;
    if (c->a[0])
        heartbeat_confirm();
    heartbeat_beat(machine_now());
    return VX_OK;
}

static uint32_t (*const operation[VX_OP_END])(struct call *) = {
    [VX_OP_close] = op_close,
    [VX_OP_window_create] = op_window_create,
    [VX_OP_trace_rings] = op_trace_rings,
    [VX_OP_trace_mask] = op_trace_mask,
    [VX_OP_trap_create] = op_trap_create,
    [VX_OP_trap_call] = op_trap_call,
    [VX_OP_quiesce_register] = op_quiesce_register,
    [VX_OP_line_wired] = op_line_wired,
    [VX_OP_line_message] = op_line_message,
    [VX_OP_line_ack] = op_line_ack,
    [VX_OP_line_info] = op_line_info,
    [VX_OP_line_steer] = op_line_steer,
    [VX_OP_ports_grant] = op_ports_grant,
    [VX_OP_stream_create] = op_stream_create,
    [VX_OP_stream_attach] = op_stream_attach,
    [VX_OP_stream_detach] = op_stream_detach,
    [VX_OP_stream_reach] = op_stream_reach,
    [VX_OP_stream_notify] = op_stream_notify,
    [VX_OP_stream_faults] = op_stream_faults,
    [VX_OP_stream_exclude] = op_stream_exclude,
    [VX_OP_lease_root] = op_lease_root,
    [VX_OP_lease_derive] = op_lease_derive,
    [VX_OP_lease_end] = op_lease_end,
    [VX_OP_lease_done] = op_lease_done,
    [VX_OP_lease_state] = op_lease_state,
    [VX_OP_lease_notify] = op_lease_notify,
    [VX_OP_attenuate] = op_attenuate,
    [VX_OP_copy] = op_copy,
    [VX_OP_info] = op_info,
    [VX_OP_mem_create] = op_mem_create,
    [VX_OP_mem_resize] = op_mem_resize,
    [VX_OP_mem_supply] = op_mem_supply,
    [VX_OP_mem_dirty] = op_mem_dirty,
    [VX_OP_mem_evict] = op_mem_ranged,
    [VX_OP_mem_fail] = op_mem_ranged,
    [VX_OP_map] = op_map,
    [VX_OP_unmap] = op_unmap,
    [VX_OP_protect] = op_protect,
    [VX_OP_domain_create] = op_domain_create,
    [VX_OP_domain_kill] = op_domain_kill,
    [VX_OP_domain_info] = op_domain_info,
    [VX_OP_fault_bind] = op_fault_bind,
    [VX_OP_domain_watch] = op_domain_watch,
    [VX_OP_debug_stop] = op_debug_stop,
    [VX_OP_debug_get_regs] = op_debug_get_regs,
    [VX_OP_debug_set_regs] = op_debug_set_regs,
    [VX_OP_debug_read] = op_debug_read,
    [VX_OP_debug_write] = op_debug_write,
    [VX_OP_thread_create] = op_thread_create,
    [VX_OP_thread_start] = op_thread_start,
    [VX_OP_thread_exit] = op_thread_exit,
    [VX_OP_thread_self] = op_thread_self,
    [VX_OP_thread_set_tls] = op_thread_set_tls,
    [VX_OP_thread_info] = op_thread_info,
    [VX_OP_sched_create] = op_sched_create,
    [VX_OP_sched_configure] = op_sched_configure,
    [VX_OP_sched_info] = op_sched_info,
    [VX_OP_sched_bind] = op_sched_bind,
    [VX_OP_yield] = op_yield,
    [VX_OP_domain_exit] = op_domain_exit,
    [VX_OP_log_write] = op_log_write,
    [VX_OP_random_read] = op_random_read,
    [VX_OP_random_add] = op_random_add,
    [VX_OP_addr_wait] = op_addr_wait,
    [VX_OP_addr_wake] = op_addr_wake,
    [VX_OP_signal_create] = op_signal_create,
    [VX_OP_signal_raise] = op_signal_raise,
    [VX_OP_signal_wait] = op_signal_wait,
    [VX_OP_doorbell_create] = op_doorbell_create,
    [VX_OP_doorbell_ring] = op_doorbell_ring,
    [VX_OP_pressure_bind] = op_pressure_bind,
    [VX_OP_counter_create] = op_counter_create,
    [VX_OP_counter_signal] = op_counter_signal,
    [VX_OP_counter_wait] = op_counter_wait,
    [VX_OP_counter_page] = op_counter_page,
    [VX_OP_log_watch] = op_log_watch,
    [VX_OP_waitset_create] = op_waitset_create,
    [VX_OP_waitset_watch] = op_waitset_watch,
    [VX_OP_waitset_wait] = op_waitset_wait,
    [VX_OP_thread_cancel] = op_thread_cancel,
    [VX_OP_endpoint_create] = op_endpoint_create,
    [VX_OP_badge_create] = op_badge_create,
    [VX_OP_call] = op_call,
    [VX_OP_call_start] = op_call_start,
    [VX_OP_call_result] = op_call_result,
    [VX_OP_call_cancel] = op_call_cancel,
    [VX_OP_recv] = op_recv,
    [VX_OP_reply] = op_reply,
    [VX_OP_reply_recv] = op_reply_recv,
    [VX_OP_destroy] = op_destroy,
    [VX_OP_heartbeat] = op_heartbeat,
};

// Steps 1 to 3 of the check order (M01-1 §3.3), from the table.
static uint32_t check(struct call *c, unsigned number)
{
    for (unsigned i = 0; i < 3; i++) {
        const struct arg *a = &table[number].arg[i];
        if (a->form == ARG_NONE || ((a->form == ARG_OPTIONAL || a->form == ARG_SOURCE) && !c->a[i]))
            continue;
        uint32_t kinds =
            a->any ? UINT32_MAX : 1u << a->kind[0] | (a->kind[1] ? 1u << a->kind[1] : 0);
        if (a->form == ARG_SOURCE) {
            kinds = 0;
            for (unsigned k = 0; k < VX_KIND_COUNT; k++)
                kinds |= source_right[k] ? 1u << k : 0;
        }
        // reply_recv that has replied: its token is gone.
        if (number == VX_OP_reply_recv && !i && c->thread->op.replied)
            continue;
        uint32_t status = handle_get(&c->domain->handles, c->a[i], kinds, &c->handle[i]);
        // A token whose call has ended is consumed (M01-1 §3.4).
        if (status == VX_REVOKED && !i && (number == VX_OP_reply || number == VX_OP_reply_recv))
            handle_close_kind(&c->domain->handles, c->a[0], VX_KIND_REPLY);
        if (status != VX_OK)
            return status;
    }
    for (unsigned i = 0; i < 3; i++) {
        const struct arg *a = &table[number].arg[i];
        if (!c->handle[i].object)
            continue;
        uint32_t need = a->form == ARG_SOURCE ? source_right[c->handle[i].kind]
                        : a->any || c->handle[i].kind == a->kind[0] ? a->right[0]
                                                                    : a->right[1];
        if (need & ~c->handle[i].rights)
            return VX_NO_RIGHTS;
    }
    return VX_OK;
}

void sync_register(void)
{
    signal_register();
    counter_register();
    ipc_register();
    debug_register();
    waitset_register();
    lease_register();
    window_register();
    trap_register();
    line_register();
    ports_register();
    stream_register();
    addr_init();
}

void syscall(void)
{
    struct thread *t = sched_current();
    // A thread of an ending domain does nothing more.
    if (atomic_load(&t->kill))
        return;
    struct call c = {.thread = t, .domain = t->domain};
    uint64_t number = machine_reg_number(&t->regs);
    for (unsigned i = 0; i < 6; i++)
        c.a[i] = machine_reg_arg(&t->regs, i);
    // What an earlier call left is released when another one comes.
    if (t->op.number && (t->op.number != number || memcmp(t->op.arg, c.a, sizeof c.a) != 0))
        thread_release_op(t);
    // A rewound wait that did not end with its event takes none: it is over.
    if (t->op.waiting) {
        t->op.waiting = false;
        enum wait_reason why = WAIT_REASON(mc_load(&t->wait_word, memory_order_relaxed));
        if (why != WAIT_EVENT) {
            thread_release_op(t);
            machine_reg_result(&t->regs, wait_status(why), c.result);
            return;
        }
    }

    uint32_t status;
    if (t->op.call) {
        // A woken caller collects: its handle may have gone meanwhile.
        status = ipc_collect(t);
        if (status != WAIT_BLOCKED) // the reply's page is wanted: the call is still ours
            thread_release_op(t);
    } else if (!number || number >= VX_OP_END) {
        status = VX_INVALID;
    } else if (!operation[number]) {
        status = VX_UNSUPPORTED;
    } else if (number == VX_OP_close) {
        status = op_close(&c); // an ended object's handle must be closable
    } else if (number == VX_OP_destroy && t->op.doomed) {
        status = op_destroy(&c); // its handle answers revoked by now
    } else {
        status = check(&c, (unsigned)number);
        if (status == VX_OK)
            status = operation[number](&c);
        else if (t->op.number)
            // A call part done whose handles no longer hold is over: what it
            // had claimed is let go.
            thread_release_op(t);
    }
    for (unsigned i = 0; i < 3; i++)
        handle_release(&c.handle[i]);
    // A blocked thread's registers and op are its waker's now.
    if (status == WAIT_BLOCKED)
        return;
    if (c.again) {
        machine_reg_rewind(&t->regs);
        return;
    }
    if (status != VX_OK)
        memset(c.result, 0, sizeof c.result);
    machine_reg_result(&t->regs, status, c.result);
}

void thread_fault(uint64_t va, unsigned access, uint64_t pc)
{
    struct thread *t = sched_current();
    trace_event(TRACE_FAULT, t->id, va, pc);
    uint32_t kind = VX_FAULT_PERMISSION;
    if (access) {
        switch (space_fault(&t->domain->space, va, access)) {
        case FAULT_DONE:
            return;
        case FAULT_UNMAPPED:
            kind = VX_FAULT_UNMAPPED;
            break;
        case FAULT_PERMISSION:
            break;
        case FAULT_BUS:
            kind = VX_FAULT_BUS;
            break;
        case FAULT_NO_MEMORY:
            kind = VX_FAULT_NO_MEMORY;
            break;
        case FAULT_PAGER:
            kind = VX_FAULT_PAGER;
            break;
        case FAULT_BLOCKED:
            return; // the instruction runs again when it is woken
        }
    }
    fault_deliver(kind, va, access, pc);
}
