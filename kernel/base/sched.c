// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/killmark.h>
#include <kbase/sched.h>
#include <kbase/trace.h>
#include <rt/panic.h>
#include <rt/string.h>

#define LOOK_NS UINT64_C(2000000) // a waiting thread that outranks is seen
#define WORK_NS UINT64_C(1000000) // queued work is not left
#define WAKE_BATCH 32
#define NEVER UINT64_MAX

struct core {
    struct lock run_lock;
    struct {
        struct thread *head, *tail;
    } ready[VX_PRIORITIES];
    uint64_t ready_bits[VX_PRIORITIES / 64];
    _Atomic uint32_t count;            // ready here
    _Atomic uint32_t running_priority; // of current, or 0 for idle
    _Atomic bool idle;

    struct lock deadline_lock;
    struct thread *heap; // by wake_at

    // This core's own.
    struct thread *current;
    uint64_t charged_at, slice_left;
    bool yield;
    bool work;         // notify or reclaim work is queued
    uint64_t work_due; // when the next step of reclaim is run
    uint64_t tick_ns;  // the longest this core stays without a tick, 0 for any
    uint64_t busy_from;
};

static struct core core[VX_CORES_MAX];
static unsigned cores = 1;
static struct vx_support_core *report;

static struct core *here(void)
{
    return &core[machine_core()];
}

void sched_report(struct vx_support_core *entries)
{
    report = entries;
}

// This core's entry, when it goes from idle to running or back. The sequence is
// odd while it is written. `since` is the counter's value, which a reader has.
static void report_load(unsigned i, bool busy)
{
    if (!report || (bool)report[i].running == busy)
        return;
    struct vx_support_core *r = &report[i];
    uint64_t sequence = r->sequence, now = machine_ticks();
    atomic_store((_Atomic uint64_t *)&r->sequence, sequence + 1);
    if (!busy)
        r->busy_ns += machine_now() - core[i].busy_from;
    else
        core[i].busy_from = machine_now();
    r->since = now;
    r->running = busy;
    atomic_store((_Atomic uint64_t *)&r->sequence, sequence + 2);
}

void sched_init(unsigned n)
{
    cores = n;
    memset(core, 0, sizeof core);
    for (unsigned i = 0; i < VX_CORES_MAX; i++) {
        core[i].run_lock = (struct lock)LOCK_INIT(RANK_RUNQUEUE);
        core[i].deadline_lock = (struct lock)LOCK_INIT(RANK_DEADLINE);
        core[i].idle = true;
    }
}

void sched_add_core(void)
{
    cores++;
}

unsigned sched_cores(void)
{
    return cores;
}

struct thread *sched_current(void)
{
    return here()->current;
}

// ---- ready lists, under the run lock ----

static void link(struct core *c, struct thread *t, unsigned p, bool front)
{
    t->queued_priority = (uint8_t)p;
    struct thread **head = &c->ready[p].head, **tail = &c->ready[p].tail;
    t->ready_next = t->ready_prev = nullptr;
    if (!*head) {
        *head = *tail = t;
    } else if (front) {
        t->ready_next = *head;
        (*head)->ready_prev = t;
        *head = t;
    } else {
        t->ready_prev = *tail;
        (*tail)->ready_next = t;
        *tail = t;
    }
    c->ready_bits[p / 64] |= UINT64_C(1) << (p % 64);
    atomic_fetch_add(&c->count, 1);
}

static void unlink(struct core *c, struct thread *t)
{
    unsigned p = t->queued_priority;
    if (t->ready_prev)
        t->ready_prev->ready_next = t->ready_next;
    else
        c->ready[p].head = t->ready_next;
    if (t->ready_next)
        t->ready_next->ready_prev = t->ready_prev;
    else
        c->ready[p].tail = t->ready_prev;
    if (!c->ready[p].head)
        c->ready_bits[p / 64] &= ~(UINT64_C(1) << (p % 64));
    atomic_fetch_sub(&c->count, 1);
    atomic_store(&t->queued_core, NO_CORE);
}

// The highest ready priority, or -1.
static int top(const struct core *c)
{
    for (int w = VX_PRIORITIES / 64 - 1; w >= 0; w--) {
        if (c->ready_bits[w])
            return w * 64 + 63 - __builtin_clzll(c->ready_bits[w]);
    }
    return -1;
}

// Where a thread goes: its last core if idle, else an idle one, else the least
// loaded.
static unsigned place(const struct thread *t)
{
    unsigned last = atomic_load(&t->core);
    if (last < cores && atomic_load(&core[last].idle) && !atomic_load(&core[last].count))
        return last;
    unsigned best = machine_core(), load = UINT32_MAX;
    for (unsigned i = 0; i < cores; i++) {
        unsigned n = atomic_load(&core[i].count) + !atomic_load(&core[i].idle);
        if (n < load) {
            load = n;
            best = i;
        }
    }
    return best;
}

// A thread waits on a busy core: one idle core is woken to steal it.
static void kick_idle(unsigned except)
{
    for (unsigned i = 0; i < cores; i++) {
        if (i != except && i != machine_core() && atomic_load(&core[i].idle)) {
            machine_kick(i);
            return;
        }
    }
}

// Puts a ready thread on a core's list. Ends it instead if it has been killed.
static void enqueue(struct thread *t, unsigned where, bool front)
{
    struct core *c = &core[where];
    bool killed = false, kick = false, waits = false;
    {
        LOCKED(&c->run_lock);
        atomic_store(&t->queued_core, where);
        unsigned p = atomic_load(&t->priority);
        link(c, t, p, front);
        // After queued_core is stored: a killer that missed us is seen here.
        if (kill_marked(&t->kill)) {
            unlink(c, t);
            atomic_store(&t->state, THREAD_EXITED);
            killed = true;
        } else {
            bool idle = atomic_load(&c->idle);
            kick = idle || p > atomic_load(&c->running_priority);
            // Behind the running thread, or behind one already queued.
            waits = !idle || atomic_load(&c->count) > 1;
        }
    }
    if (killed)
        thread_finish(t);
    else {
        if (kick && where != machine_core())
            machine_kick(where);
        if (waits)
            kick_idle(where);
    }
}

bool sched_take_ready(struct thread *t)
{
    unsigned where = atomic_load(&t->queued_core);
    if (where == NO_CORE)
        return false; // being enqueued or picked: they read the mark
    struct core *c = &core[where];
    LOCKED(&c->run_lock);
    uint32_t ready = THREAD_READY;
    if (atomic_load(&t->queued_core) != where ||
        !atomic_compare_exchange_strong(&t->state, &ready, THREAD_EXITED))
        return false;
    unlink(c, t);
    return true;
}

void sched_requeue(struct thread *t)
{
    unsigned where = atomic_load(&t->queued_core);
    if (where == NO_CORE) {
        if (atomic_load(&t->state) == THREAD_RUNNING)
            machine_kick(atomic_load(&t->core));
        return;
    }
    struct core *c = &core[where];
    bool kick = false;
    {
        LOCKED(&c->run_lock);
        if (atomic_load(&t->queued_core) == where) {
            unsigned p = atomic_load(&t->priority);
            if (p != t->queued_priority) {
                unlink(c, t);
                atomic_store(&t->queued_core, where);
                link(c, t, p, false);
                kick = p > atomic_load(&c->running_priority);
            }
        }
    }
    if (kick)
        machine_kick(where);
}

// The thread stops being on a core it had left to be elsewhere.
static void make_ready(struct thread *t)
{
    if (!on_core_make_ready(&t->on_core))
        return; // its core has not left it: that core will enqueue it
    atomic_store(&t->state, THREAD_READY);
    enqueue(t, place(t), false);
}

bool sched_start(struct thread *t)
{
    uint32_t created = THREAD_CREATED;
    if (!atomic_compare_exchange_strong(&t->state, &created, THREAD_READY))
        return false;
    enqueue(t, place(t), false);
    return true;
}

// ---- the deadline heap: a leftist heap, under the deadline lock ----

static uint32_t rank_of(const struct thread *t)
{
    return t ? t->heap_rank : 0;
}

static struct thread *meld(struct thread *a, struct thread *b)
{
    if (!a || !b)
        return a ? a : b;
    if (b->wake_at < a->wake_at) {
        struct thread *t = a;
        a = b;
        b = t;
    }
    a->heap_right = meld(a->heap_right, b);
    if (rank_of(a->heap_left) < rank_of(a->heap_right)) {
        struct thread *t = a->heap_left;
        a->heap_left = a->heap_right;
        a->heap_right = t;
    }
    a->heap_rank = rank_of(a->heap_right) + 1;
    return a;
}

// Removes t from the heap rooted at *root. The right spines are short.
static bool heap_remove(struct thread **root, struct thread *t)
{
    struct thread *r = *root;
    if (!r)
        return false;
    if (r == t) {
        *root = meld(r->heap_left, r->heap_right);
        return true;
    }
    if (r->wake_at > t->wake_at ||
        (!heap_remove(&r->heap_left, t) && !heap_remove(&r->heap_right, t)))
        return false;
    if (rank_of(r->heap_left) < rank_of(r->heap_right)) {
        struct thread *s = r->heap_left;
        r->heap_left = r->heap_right;
        r->heap_right = s;
    }
    r->heap_rank = rank_of(r->heap_right) + 1;
    return true;
}

bool sched_take_throttled(struct thread *t)
{
    struct core *c = &core[t->heap_core];
    bool took = false;
    {
        LOCKED(&c->deadline_lock);
        // Whoever takes it out of the heap owns the move out of throttled.
        if (t->in_heap && heap_remove(&c->heap, t)) {
            t->in_heap = false;
            took = true;
        }
    }
    if (!took)
        return false;
    // Its core may not have left it yet: then that core ends it.
    uint32_t on = ON_CORE;
    return !atomic_compare_exchange_strong(&t->on_core, &on, ON_CORE_WANTED);
}

void sched_unthrottle(struct thread *t)
{
    struct core *c = &core[t->heap_core];
    bool took = false;
    {
        LOCKED(&c->deadline_lock);
        if (t->in_heap && heap_remove(&c->heap, t)) {
            t->in_heap = false;
            took = true;
        }
    }
    if (took)
        make_ready(t);
}

// ---- budgets ----

// Under the context's lock.
static void refill(struct sched *s, uint64_t now)
{
    if (!s->budget_ns || now < s->refill_at)
        return;
    uint64_t n = (now - s->refill_at) / s->period_ns + 1;
    s->refill_at += n * s->period_ns;
    s->left_ns = s->budget_ns;
}

// Charges `ran` and returns what is left: NEVER for an unlimited context. Sets
// *wake to the next refill.
static uint64_t charge_context(struct thread *t, uint64_t ran, uint64_t now, uint64_t *wake,
                               uint64_t *quantum)
{
    for (;;) {
        struct sched *s = atomic_load(&t->sched);
        if (!s)
            return NEVER;
        LOCKED(sched_lock_of(s));
        if (atomic_load(&t->sched) != s)
            continue;
        if (quantum)
            *quantum = s->kind == VX_SCHED_TIMESHARE ? s->quantum_ns : NEVER;
        if (!s->budget_ns)
            return NEVER;
        s->left_ns = ran < s->left_ns ? s->left_ns - ran : 0;
        refill(s, now);
        *wake = s->refill_at;
        return s->left_ns;
    }
}

// The thread waits for its refill, in this core's heap. It may still be this
// core's: it leaves through on_core.
static void throttle(struct core *c, struct thread *t, uint64_t wake)
{
    atomic_store(&t->state, THREAD_THROTTLED);
    {
        LOCKED(&c->deadline_lock);
        t->wake_at = wake;
        t->heap_core = (uint32_t)(c - core);
        t->heap_left = t->heap_right = nullptr;
        t->heap_rank = 1;
        t->in_heap = true;
        c->heap = meld(c->heap, t);
    }
    // After the state: a kill that found no node is seen here.
    if (kill_marked(&t->kill) && sched_take_throttled(t))
        panic("sched: a thread this core holds was not its to mark");
}

// ---- the way out ----

static void stop_clock(struct core *c, struct thread *t, uint64_t now)
{
    uint64_t ran = now - c->charged_at;
    c->charged_at = now;
    atomic_fetch_add(&t->domain->cpu_ns, ran);
}

void sched_keep_ticking(uint64_t ns)
{
    here()->tick_ns = ns;
}

void sched_give_way(void)
{
    here()->yield = true;
}

void sched_exit(uint64_t code)
{
    struct thread *t = here()->current;
    t->exit_code = code;
    t->exiting = true;
}

// Lets go of the current thread, after the core's last write to it.
static void release(struct core *c, struct thread *t, uint64_t now, bool front, uint64_t wake,
                    bool throttled)
{
    c->current = nullptr;
    atomic_store(&c->running_priority, 0);
    cputime_stop(&t->cpu, now);
    // Another core may end its domain once it is elsewhere: leave its space
    // first (M01-3 §4.5).
    machine_space_switch(nullptr);
    machine_fp_save(t->fp);

    bool ends = t->exiting || atomic_load(&t->kill);
    if (throttled && !ends)
        throttle(c, t, wake);
    bool wanted = on_core_leave(&t->on_core);
    if (ends) {
        // Its domain may be reaped now: its tables do not stay loaded here.
        machine_space_switch(nullptr);
        thread_finish(t);
    } else if (!throttled || wanted) {
        // Preempted or yielding; or refilled before we left.
        if (!throttled || !t->in_heap) {
            atomic_store(&t->state, THREAD_READY);
            enqueue(t, (unsigned)(c - core), front);
        }
    }
    object_unpin(&t->object);
}

static struct thread *pop(struct core *c, bool last)
{
    LOCKED(&c->run_lock);
    int p = top(c);
    if (p < 0)
        return nullptr;
    struct thread *t = last ? c->ready[p].tail : c->ready[p].head;
    unlink(c, t);
    uint32_t ready = THREAD_READY;
    if (!atomic_compare_exchange_strong(&t->state, &ready, THREAD_RUNNING))
        panic("sched: a queued thread that is not ready");
    // It holds itself until it ends, so it is not dead.
    life_wait_pin(&t->object.life);
    return t;
}

// An idle core takes the last-queued thread of the busiest.
static struct thread *steal(struct core *c)
{
    unsigned self = (unsigned)(c - core), from = self, most = 0;
    for (unsigned i = 0; i < cores; i++) {
        unsigned n = atomic_load(&core[i].count);
        if (i != self && n > most) {
            most = n;
            from = i;
        }
    }
    return most ? pop(&core[from], true) : nullptr;
}

static struct thread *pick(struct core *c, uint64_t now, uint64_t *left, uint64_t *quantum)
{
    for (;;) {
        struct thread *t = pop(c, false);
        if (!t)
            t = steal(c);
        if (!t)
            return nullptr;
        atomic_store(&t->core, (uint32_t)(c - core));
        atomic_store(&t->on_core, ON_CORE);
        // After ready -> running: a killer that found it queued nowhere.
        uint64_t wake = 0;
        bool killed = kill_marked(&t->kill);
        *left = killed ? 0 : charge_context(t, 0, now, &wake, quantum);
        if (!killed && *left)
            return t;
        if (!killed)
            throttle(c, t, wake);
        bool wanted = on_core_leave(&t->on_core);
        if (killed) {
            thread_finish(t);
        } else if (wanted && !t->in_heap) {
            atomic_store(&t->state, THREAD_READY);
            enqueue(t, (unsigned)(c - core), false);
        }
        object_unpin(&t->object);
    }
}

static void arm(struct core *c, uint64_t now, uint64_t left)
{
    uint64_t at = NEVER;
    if (c->current) {
        at = now + LOOK_NS;
        if (c->slice_left != NEVER && now + c->slice_left < at)
            at = now + c->slice_left;
        if (left != NEVER && now + left < at)
            at = now + left;
    }
    // An absolute time: a thread that keeps calling in does not put it off.
    if (c->work && c->work_due < at)
        at = c->work_due > now ? c->work_due : now;
    if (c->tick_ns && now + c->tick_ns < at)
        at = now + c->tick_ns;
    {
        LOCKED(&c->deadline_lock);
        if (c->heap && c->heap->wake_at < at)
            at = c->heap->wake_at;
    }
    machine_timer_set(at);
}

// Queued notifications, and a step of reclaim when one is due.
static void run_work(struct core *c, uint64_t now)
{
    bool due = now >= c->work_due;
    if (due)
        c->work_due = now + WORK_NS;
    c->work = object_work(8, due);
}

struct thread *sched_next(void)
{
    struct core *c = here();
    uint64_t now = machine_now(), left = NEVER;
    run_work(c, now);
    struct thread *t = c->current;
    if (t) {
        uint64_t ran = now - c->charged_at, wake = 0, quantum = NEVER;
        stop_clock(c, t, now);
        left = charge_context(t, ran, now, &wake, &quantum);
        if (c->slice_left != NEVER)
            c->slice_left = quantum == NEVER      ? NEVER
                            : ran < c->slice_left ? c->slice_left - ran
                                                  : 0;
        bool ends = t->exiting || atomic_load(&t->kill);
        bool yield = c->yield, expired = !c->slice_left, throttled = !left;
        bool outranked;
        {
            LOCKED(&c->run_lock);
            outranked = top(c) > (int)atomic_load(&t->priority);
        }
        c->yield = false;
        if (!ends && !yield && !expired && !throttled && !outranked) {
            atomic_store(&c->running_priority, atomic_load(&t->priority));
            arm(c, now, left);
            return t;
        }
        // Outranked, it keeps its turn; a used quantum or a yield does not.
        release(c, t, now, outranked && !yield && !expired, wake, throttled);
    }
    uint64_t quantum = NEVER;
    // Idle before looking: an enqueue that we miss sees it and kicks.
    atomic_store(&c->idle, true);
    t = pick(c, now, &left, &quantum);
    c->current = t;
    c->yield = false;
    atomic_store(&c->idle, !t);
    report_load((unsigned)(c - core), t != nullptr);
    trace_event(TRACE_SWITCH, t ? t->id : 0, t ? t->id : 0, 0);
    if (t) {
        c->charged_at = now;
        c->slice_left = quantum;
        atomic_store(&c->running_priority, atomic_load(&t->priority));
        cputime_start(&t->cpu, now);
        machine_space_switch(&t->domain->space);
        machine_fp_load(t->fp);
        machine_tls_load(t->tls);
    } else {
        machine_space_switch(nullptr); // idle runs on the kernel-only root
    }
    // Ending threads may have queued work.
    c->work = object_work(8, 0);
    arm(c, now, left);
    return t;
}

void sched_timer(void)
{
    struct core *c = here();
    uint64_t now = machine_now();
    for (unsigned n = 0; n < WAKE_BATCH; n++) {
        struct thread *t;
        {
            LOCKED(&c->deadline_lock);
            t = c->heap;
            if (!t || t->wake_at > now)
                break;
            heap_remove(&c->heap, t);
            t->in_heap = false;
        }
        make_ready(t);
    }
}
