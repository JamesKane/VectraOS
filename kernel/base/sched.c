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
#define PICK_BATCH 8 // threads ended or parked by one pick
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
    struct timer *timers; // by latest

    // This core's own.
    struct thread *current;
    bool hint;           // the wake under way may hand over
    bool blocks;         // and the waker is about to block
    bool more;           // pick stopped at its bound with threads queued
    struct thread *heir; // handed to, while this core is to run it next
    uint64_t carry;      // of the slice of a waker that blocked
    uint64_t charged_at, slice_left;
    bool yield;
    bool work;         // notify or reclaim work is queued
    uint64_t work_due; // when the next step of reclaim is run
    uint64_t tick_ns;  // the longest this core stays without a tick, 0 for any
    uint64_t busy_from;
    uint64_t sample_due;
};

static struct core core[VX_CORES_MAX];
static _Atomic uint64_t sample_ns; // between samples; 0: none are taken
static unsigned cores = 1;
static struct vx_support_core *report;

static struct core *here(void)
{
    return &core[machine_core()];
}

void sched_sample(uint32_t hz)
{
    atomic_store(&sample_ns, hz ? UINT64_C(1000000000) / hz : 0);
}

// The sampler (system §13): the user thread a timer interrupt found running,
// if a sample is due.
static void sample(struct core *c, uint64_t now)
{
    uint64_t every = atomic_load(&sample_ns);
    if (!every || !c->current || now < c->sample_due)
        return;
    c->sample_due = now + every;
    trace_write(TRACE_SAMPLE, c->current->id, machine_reg_pc(&c->current->regs), c->current->id);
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

// Ends a thread that was taken out: at once, or from the notify queue if the
// caller has a source's lock.
static void end(struct thread *t, bool held)
{
    if (held)
        work_queue(&t->end_job, QUEUE_NOTIFY);
    else
        thread_finish(t);
}

// Puts a ready thread on a core's list. Ends it instead if it has been killed.
// Without `spread` no idle core is woken for one that waits.
static void enqueue_spread(struct thread *t, unsigned where, bool front, bool held, bool spread)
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
        end(t, held);
    else {
        if (kick && where != machine_core())
            machine_kick(where);
        if (waits && spread)
            kick_idle(where);
    }
}

static void enqueue(struct thread *t, unsigned where, bool front, bool held)
{
    enqueue_spread(t, where, front, held, true);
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
static void make_ready(struct thread *t, bool held)
{
    if (!on_core_make_ready(&t->on_core))
        return; // its core has not left it: that core will enqueue it
    atomic_store(&t->state, THREAD_READY);
    enqueue(t, place(t), false, held);
}

void sched_hint(bool on)
{
    here()->hint = on;
}

void sched_about_to_block(bool on)
{
    here()->blocks = on;
}

// A timeshare context with no budget.
static bool plain(const struct thread *t)
{
    for (;;) {
        struct sched *s = atomic_load(&t->sched);
        if (!s)
            return false;
        LOCKED(sched_lock_of(s));
        if (atomic_load(&t->sched) != s)
            continue;
        return s->kind == VX_SCHED_TIMESHARE && !s->budget_ns;
    }
}

// Handover (M01-4 §4.6): the woken thread goes to the front of the waker's
// queue, between equals only and one at a time, when no core is idle or the
// waker is about to block. A waker with no slice left has nothing to hand over.
static bool hand_over(struct core *c, struct thread *t)
{
    if (!c->hint || c->heir || !c->current || t == c->current ||
        atomic_load(&t->priority) != atomic_load(&c->current->priority))
        return false;
    if (c->slice_left != NEVER && machine_now() - c->charged_at >= c->slice_left)
        return false;
    for (unsigned i = 0; !c->blocks && i < cores; i++) {
        if (atomic_load(&core[i].idle))
            return false;
    }
    return plain(t) && plain(c->current);
}

void sched_wake(struct thread *t, bool held)
{
    struct core *c = here();
    if (!hand_over(c, t)) {
        make_ready(t, held);
        return;
    }
    if (!on_core_make_ready(&t->on_core))
        return;
    atomic_store(&t->state, THREAD_READY);
    c->heir = t;
    // This core is about to be free for it: an idle one would steal it.
    enqueue_spread(t, (unsigned)(c - core), true, held, !c->blocks);
}

// The core is about to run t, or idle. An heir that is not t and still waits
// here is left to an idle core. The pointer may name a thread since ended: only
// its queued_core is looked at.
static void give_up_heir(struct core *c, const struct thread *t)
{
    struct thread *heir = c->heir;
    if (!heir || heir == t)
        return;
    unsigned self = (unsigned)(c - core);
    bool queued;
    {
        LOCKED(&c->run_lock);
        queued = atomic_load(&heir->queued_core) == self;
    }
    if (queued)
        kick_idle(self);
    c->heir = nullptr;
    c->carry = 0;
}

bool sched_start(struct thread *t)
{
    uint32_t created = THREAD_CREATED;
    if (!atomic_compare_exchange_strong(&t->state, &created, THREAD_READY))
        return false;
    enqueue(t, place(t), false, false);
    return true;
}

// ---- deadlines, under a core's deadline lock ----

static void (*call_expired)(struct timer *);

void timer_set_call_expired(void (*expired)(struct timer *))
{
    call_expired = expired;
}

static void arm_on(struct core *c, struct timer *t, uint64_t deadline, uint64_t latest)
{
    LOCKED(&c->deadline_lock);
    t->deadline = deadline;
    t->latest = latest;
    atomic_store(&t->core, (uint32_t)(c - core));
    t->in_heap = true;
    timer_heap_insert(&c->timers, t);
}

void timer_arm(struct timer *t, uint64_t deadline, uint64_t leeway)
{
    arm_on(here(), t, deadline, deadline + leeway < deadline ? NEVER : deadline + leeway);
}

// Under its core's deadline lock.
static void take_out(struct core *c, struct timer *t)
{
    timer_heap_remove(&c->timers, t);
    t->in_heap = false;
}

// The deadline lock of the core whose heap t is in, taken; null if it is in
// none. The node may move while the lock is waited for.
static struct core *lock_heap_of(struct timer *t)
{
    for (;;) {
        struct core *c = &core[atomic_load(&t->core)];
        lock_acquire(&c->deadline_lock);
        bool in = atomic_load(&t->in_heap); // before the core: see timer.h
        if (in && &core[atomic_load(&t->core)] == c)
            return c;
        lock_release(&c->deadline_lock);
        if (!in)
            return nullptr;
    }
}

bool timer_cancel(struct timer *t)
{
    struct core *c = lock_heap_of(t);
    if (!c)
        return false;
    take_out(c, t);
    lock_release(&c->deadline_lock);
    return true;
}

// Takes a throttled thread's refill out: the caller owns the move out of
// throttled. A blocked thread's node is its wait's, and stays.
static bool take_refill(struct thread *t)
{
    struct core *c = lock_heap_of(&t->timer);
    if (!c)
        return false;
    bool throttled = atomic_load(&t->state) == THREAD_THROTTLED;
    if (throttled)
        take_out(c, &t->timer);
    lock_release(&c->deadline_lock);
    return throttled;
}

bool sched_take_throttled(struct thread *t)
{
    if (!take_refill(t))
        return false;
    // Its core may not have left it yet: then that core ends it.
    uint32_t on = ON_CORE;
    return !atomic_compare_exchange_strong(&t->on_core, &on, ON_CORE_WANTED);
}

// ---- held by a debugger (M01-1 §3.4) ----
//
// The stop mark works as the kill mark does: the debugger stores it and then
// reads the state, the core that moves the thread towards user mode publishes
// the state and then reads the mark, all seq_cst. Held, the thread is in
// THREAD_STOPPED, and three parties may move it out: the core that put it there
// (the mark was cleared, or a kill came), the resume and the killer. The one
// whose compare-and-swap wins acts; on_core then says whether it or the core
// still holding the thread does the rest.

void sched_unstop(struct thread *t)
{
    uint32_t stopped = THREAD_STOPPED;
    if (atomic_compare_exchange_strong(&t->state, &stopped, THREAD_READY) &&
        on_core_make_ready(&t->on_core))
        enqueue(t, place(t), false, false);
}

bool sched_take_stopped(struct thread *t)
{
    uint32_t stopped = THREAD_STOPPED;
    if (!atomic_compare_exchange_strong(&t->state, &stopped, THREAD_EXITED))
        return false;
    // Its core may not have left it yet: then that core ends it.
    uint32_t on = ON_CORE;
    return !atomic_compare_exchange_strong(&t->on_core, &on, ON_CORE_WANTED);
}

// The core that holds t, instead of running it.
static void hold_stopped(struct thread *t)
{
    atomic_store(&t->state, THREAD_STOPPED);
    // After the state: a resume or a kill that did not find it held is seen.
    if (!atomic_load(&t->stop))
        sched_unstop(t);
    if (kill_marked(&t->kill) && sched_take_stopped(t))
        panic("sched: a thread this core holds was not its to mark");
}

// A held thread was taken out before its core had left it.
static void stopped_left(struct core *c, struct thread *t)
{
    if (atomic_load(&t->state) == THREAD_EXITED)
        thread_finish(t);
    else
        enqueue(t, (unsigned)(c - core), false, false);
}

void sched_unthrottle(struct thread *t)
{
    if (take_refill(t))
        make_ready(t, false);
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

#if __STDC_HOSTED__
void (*sched_test_between)(struct thread *t);
#endif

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

// Whether the thread's context, as it now is, has a refill to wait for no
// sooner than wake.
static bool owes(struct thread *t, uint64_t wake)
{
    for (;;) {
        struct sched *s = atomic_load(&t->sched);
        if (!s)
            return false;
        LOCKED(sched_lock_of(s));
        if (atomic_load(&t->sched) != s)
            continue;
        // A sooner one, of a context bound meanwhile: picked again, it is
        // throttled until then.
        return s->budget_ns && !s->left_ns && s->refill_at >= wake;
    }
}

// The thread waits for its refill, in this core's heap. It may still be this
// core's: it leaves through on_core.
static void throttle(struct core *c, struct thread *t, uint64_t wake)
{
    SCHED_TEST_BETWEEN(t);
    atomic_store(&t->state, THREAD_THROTTLED);
    arm_on(c, &t->timer, wake, wake);
    // After the state: a kill that found no node is seen here.
    if (kill_marked(&t->kill) && sched_take_throttled(t))
        panic("sched: a thread this core holds was not its to mark");
    // The context was read before the state was set: one configured or bound
    // between found nobody waiting.
    if (!owes(t, wake))
        sched_unthrottle(t);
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
    // The shortest asked for holds: several things ask.
    struct core *c = here();
    if (!c->tick_ns || (ns && ns < c->tick_ns))
        c->tick_ns = ns;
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

    // A blocked thread is its waker's, killed or not.
    bool blocked = atomic_load(&t->state) == THREAD_BLOCKED;
    bool ends = !blocked && (t->exiting || atomic_load(&t->kill));
    throttled = throttled && !blocked;
    bool held = !blocked && !ends && !throttled && atomic_load(&t->stop);
    if (throttled && !ends)
        throttle(c, t, wake);
    else if (held)
        hold_stopped(t);
    bool wanted = on_core_leave(&t->on_core);
    if (blocked) {
        if (wanted) { // woken before we left
            atomic_store(&t->state, THREAD_READY);
            enqueue(t, (unsigned)(c - core), false, false);
        }
    } else if (ends) {
        // Its domain may be reaped now: its tables do not stay loaded here.
        machine_space_switch(nullptr);
        thread_finish(t);
    } else if (held) {
        if (wanted)
            stopped_left(c, t);
    } else if (!throttled || wanted) {
        // Preempted or yielding; or refilled before we left.
        if (!throttled || !t->timer.in_heap) {
            atomic_store(&t->state, THREAD_READY);
            enqueue(t, (unsigned)(c - core), front, false);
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
    c->more = false;
    for (unsigned passed = 0; passed < PICK_BATCH; passed++) {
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
        bool stopped = !killed && *left && atomic_load(&t->stop);
        if (!killed && *left && !stopped)
            return t;
        if (stopped)
            hold_stopped(t);
        else if (!killed)
            throttle(c, t, wake);
        bool wanted = on_core_leave(&t->on_core);
        if (killed) {
            thread_finish(t);
        } else if (stopped) {
            if (wanted)
                stopped_left(c, t);
        } else if (wanted && !t->timer.in_heap) {
            atomic_store(&t->state, THREAD_READY);
            enqueue(t, (unsigned)(c - core), false, false);
        }
        object_unpin(&t->object);
    }
    // The rest after this core has been entered again (every masked section is
    // bounded).
    c->more = true;
    return nullptr;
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
    } else if (c->more) {
        at = now; // idle only long enough to take what is pending
    }
    // An absolute time: a thread that keeps calling in does not put it off.
    if (c->work && c->work_due < at)
        at = c->work_due > now ? c->work_due : now;
    if (c->tick_ns && now + c->tick_ns < at)
        at = now + c->tick_ns;
    uint64_t every = atomic_load(&sample_ns);
    if (every && c->current) {
        uint64_t due = c->sample_due > now ? c->sample_due : now + every;
        c->sample_due = due;
        if (due < at)
            at = due;
    }
    // Work run since the pick may have made a thread ready here, and no core
    // interrupts itself for that: without this an idle core sleeps on it.
    {
        LOCKED(&c->run_lock);
        int p = top(c);
        if (p >= 0 && (!c->current || p > (int)atomic_load(&c->current->priority)))
            at = now;
    }
    {
        LOCKED(&c->deadline_lock);
        struct timer *first = timer_heap_first(c->timers);
        if (first && first->latest < at)
            at = first->latest;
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
        bool blocked = atomic_load(&t->state) == THREAD_BLOCKED;
        bool ends = t->exiting || atomic_load(&t->kill);
        bool yield = c->yield, expired = !c->slice_left, throttled = !left;
        bool stopped = atomic_load(&t->stop);
        bool outranked;
        {
            LOCKED(&c->run_lock);
            outranked = top(c) > (int)atomic_load(&t->priority);
        }
        c->yield = false;
        if (!blocked && !ends && !yield && !expired && !throttled && !outranked && !stopped) {
            atomic_store(&c->running_priority, atomic_load(&t->priority));
            give_up_heir(c, t);
            arm(c, now, left);
            return t;
        }
        // Outranked, it keeps its turn; a used quantum or a yield does not.
        // A slice that ran out since the wake is not renewed for the heir.
        if (c->heir && blocked)
            c->carry = c->slice_left ? c->slice_left : 1;
        release(c, t, now, outranked && !yield && !expired, wake, throttled);
    }
    uint64_t quantum = NEVER;
    // Idle before looking: an enqueue that we miss sees it and kicks.
    atomic_store(&c->idle, true);
    t = pick(c, now, &left, &quantum);
    // It runs for what was left of its waker's slice.
    if (t && t == c->heir) {
        if (c->carry && c->carry != NEVER)
            quantum = c->carry;
        c->heir = nullptr;
        c->carry = 0;
    }
    c->current = t;
    c->yield = false;
    atomic_store(&c->idle, !t);
    report_load((unsigned)(c - core), t != nullptr);
    trace_event(TRACE_SWITCH, t ? t->id : 0, t ? t->id : 0, 0);
    if (t) {
        wait_resumed(t);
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
    give_up_heir(c, t);
    arm(c, now, left);
    return t;
}

void sched_timer(void)
{
    struct core *c = here();
    uint64_t now = machine_now();
    sample(c, now);
    struct {
        struct timer *timer;
        bool refill;
    } due[WAKE_BATCH];
    unsigned n = 0;
    {
        LOCKED(&c->deadline_lock);
        for (unsigned popped = 0; popped < WAKE_BATCH; popped++) {
            struct timer *first = timer_heap_first(c->timers);
            if (!first || first->deadline > now)
                break;
            take_out(c, first);
            bool refill = false;
            if (first->kind == TIMER_THREAD) {
                struct thread *t = CONTAINER_OF(first, struct thread, timer);
                refill = atomic_load(&t->state) == THREAD_THROTTLED;
                // A wait is claimed here, with its node still found.
                if (!refill && !wait_claim_thread(t, WAIT_TIMEOUT))
                    continue;
            }
            due[n].timer = first;
            due[n].refill = refill;
            n++;
        }
    }
    for (unsigned i = 0; i < n; i++) {
        if (due[i].timer->kind == TIMER_CALL) {
            call_expired(due[i].timer);
            continue;
        }
        struct thread *t = CONTAINER_OF(due[i].timer, struct thread, timer);
        if (due[i].refill)
            make_ready(t, false);
        else
            wait_finish(t, false);
    }
}
