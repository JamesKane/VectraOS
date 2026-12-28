// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/klogring.h>
#include <kbase/random.h>
#include <kbase/syscall.h>
#include <kbase/trace.h>
#include <rt/string.h>

void (*fault_report)(uint64_t thread, uint32_t kind, uint64_t va, uint64_t pc);

// ---- the table: what the common entry checks before an operation ----

enum arg_form : uint8_t {
    ARG_NONE,
    ARG_HANDLE,
    ARG_OPTIONAL,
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
#define SOURCE {ARG_HANDLE, true, {0}, {0}}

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
    c->result[0] = o->kind;
    c->result[1] = c->handle[0].rights;
    if (o->kind == VX_KIND_MEMORY) {
        struct memory *m = (struct memory *)o;
        LOCKED(&m->lock);
        c->result[2] = m->pages;
        c->result[3] = m->flags;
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

static uint32_t op_mem_create(struct call *c)
{
    uint64_t extra = c->a[1], pages = c->a[2], flags = c->a[3], max = c->a[4];
    if (c->thread->op.number)
        return fill(c);
    if (flags > UINT32_MAX)
        return VX_INVALID;
    if (flags & VX_MEM_PAGED)
        return VX_UNSUPPORTED; // pagers are M2
    if (flags & VX_MEM_CONTIGUOUS)
        return VX_UNSUPPORTED; // needs a stream: M4
    if (c->a[0] || extra)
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
    if (status == VX_OK && !done) {
        c->again = true;
        return VX_OK;
    }
    c->result[0] = op->old_pages;
    thread_release_op(c->thread);
    return status;
}

static uint32_t op_map(struct call *c)
{
    uint64_t offset = c->a[2], length = c->a[3], hint = c->a[4], access = c->a[5];
    struct memory *m = (struct memory *)c->handle[1].object;
    if (m->object.kind != VX_KIND_MEMORY)
        return VX_UNSUPPORTED; // windows are M4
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
    return VX_OK;
}

static uint32_t op_domain_info(struct call *c)
{
    struct domain *d = domain_of(c, 0);
    bool dead = domain_is_dead(d);
    c->result[0] = dead ? d->end_code : 0;
    c->result[1] = dead ? d->cause : VX_CAUSE_LIVE;
    c->result[2] = atomic_load(&d->cpu_ns);
    c->result[3] = (account_used(d->account) + PAGE_SIZE - 1) / PAGE_SIZE;
    return VX_OK;
}

static uint32_t op_domain_exit(struct call *c)
{
    domain_kill(c->domain, VX_CAUSE_EXIT, c->a[0]);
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

static uint32_t op_thread_exit(struct call *c)
{
    uint64_t clear = c->a[1];
    if (clear && clear % 4 == 0) {
        uint32_t zero = 0;
        (void)space_copy_out(&c->domain->space, clear, &zero, sizeof zero); // if writable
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
    c->result[0] = state; // the two enums are one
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

// ---- log and randomness ----

static uint32_t op_log_write(struct call *c)
{
    uint64_t severity = c->a[0], va = c->a[1], length = c->a[2];
    if (!(c->domain->authorities & VX_AUTH_LOG))
        return VX_NO_RIGHTS;
    if (severity > UINT8_MAX || length > VX_LOG_TEXT)
        return VX_INVALID;
    char text[VX_LOG_TEXT];
    uint32_t status = space_copy_in(&c->domain->space, text, va, length);
    if (status == VX_OK)
        log_write((uint8_t)severity, (uint32_t)c->domain->id, text, length);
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

static uint32_t (*const operation[VX_OP_END])(struct call *) = {
    [VX_OP_close] = op_close,
    [VX_OP_attenuate] = op_attenuate,
    [VX_OP_copy] = op_copy,
    [VX_OP_info] = op_info,
    [VX_OP_mem_create] = op_mem_create,
    [VX_OP_mem_resize] = op_mem_resize,
    [VX_OP_map] = op_map,
    [VX_OP_unmap] = op_unmap,
    [VX_OP_protect] = op_protect,
    [VX_OP_domain_create] = op_domain_create,
    [VX_OP_domain_kill] = op_domain_kill,
    [VX_OP_domain_info] = op_domain_info,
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
};

// Steps 1 to 3 of the check order (M01-1 §3.3), from the table.
static uint32_t check(struct call *c, unsigned number)
{
    for (unsigned i = 0; i < 3; i++) {
        const struct arg *a = &table[number].arg[i];
        if (a->form == ARG_NONE || (a->form == ARG_OPTIONAL && !c->a[i]))
            continue;
        uint32_t kinds =
            a->any ? UINT32_MAX : 1u << a->kind[0] | (a->kind[1] ? 1u << a->kind[1] : 0);
        uint32_t status = handle_get(&c->domain->handles, c->a[i], kinds, &c->handle[i]);
        if (status != VX_OK)
            return status;
    }
    for (unsigned i = 0; i < 3; i++) {
        const struct arg *a = &table[number].arg[i];
        if (!c->handle[i].object)
            continue;
        uint32_t need =
            a->any || c->handle[i].object->kind == a->kind[0] ? a->right[0] : a->right[1];
        if (need & ~c->handle[i].rights)
            return VX_NO_RIGHTS;
    }
    return VX_OK;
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

    uint32_t status;
    if (!number || number >= VX_OP_END) {
        status = VX_INVALID;
    } else if (!operation[number]) {
        status = VX_UNSUPPORTED;
    } else if (number == VX_OP_close) {
        status = op_close(&c); // an ended object's handle must be closable
    } else {
        status = check(&c, (unsigned)number);
        if (status == VX_OK)
            status = operation[number](&c);
    }
    for (unsigned i = 0; i < 3; i++)
        handle_release(&c.handle[i]);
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
        }
    }
    if (fault_report)
        fault_report(t->id, kind, va, pc);
    // With no fault endpoint (M2) a fault ends the domain.
    domain_kill(t->domain, VX_CAUSE_FAULT, VX_END_FAULT | kind);
}
