// SPDX-License-Identifier: BSD-2-Clause
// The checker itself. A model test is one translation unit: it defines VX_MODEL,
// includes the code under test as source and then this file, so that the code's
// atomics become scheduling points.
#include <check/mc.h>
#include <check/model.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define MC_DEPTH 4096
#define MC_BUFFER 32
#define MC_STEPS 2000

struct mc_store_entry {
    void *p;
    unsigned bytes;
    uint64_t v;
};

struct mc_thread {
    pthread_t pthread;
    bool finished, yielded;
    struct mc_store_entry buffer[MC_BUFFER];
    unsigned buffered;
};

static struct {
    const struct mc_model *model;
    pthread_mutex_t lock;
    // One each, the checker's first: only the one whose turn it is wakes.
    pthread_cond_t turn[MC_THREADS + 1];
    int running; // thread index, or -1 for the checker
    struct mc_thread thread[MC_THREADS];
    unsigned threads;

    // The choices of this execution, and how many there were at each point.
    uint16_t choice[MC_DEPTH], options[MC_DEPTH];
    unsigned depth, replay;
    unsigned preemptions, steps;
    int current;
    bool failed;
    const char *failure;
} mc = {.lock = PTHREAD_MUTEX_INITIALIZER, .running = -1};

__attribute__((constructor)) static void mc_init(void)
{
    for (int i = 0; i <= MC_THREADS; i++)
        pthread_cond_init(&mc.turn[i], nullptr);
}

static _Thread_local int mc_self = -1;

void mc_fail(const char *what)
{
    if (!mc.failed) {
        mc.failed = true;
        if (!mc.failure)
            mc.failure = what;
    }
}

static void mc_hand(int to)
{
    pthread_mutex_lock(&mc.lock);
    __atomic_store_n(&mc.running, to, __ATOMIC_RELEASE);
    pthread_cond_signal(&mc.turn[to + 1]);
    pthread_mutex_unlock(&mc.lock);
}

static void mc_await(int me)
{
    // A step is short: looking for a while costs less than sleeping and waking.
    for (int i = 0; i < 20000; i++) {
        if (__atomic_load_n(&mc.running, __ATOMIC_ACQUIRE) == me)
            return;
    }
    pthread_mutex_lock(&mc.lock);
    while (__atomic_load_n(&mc.running, __ATOMIC_ACQUIRE) != me)
        pthread_cond_wait(&mc.turn[me + 1], &mc.lock);
    pthread_mutex_unlock(&mc.lock);
}

// A model thread stops here before each operation until the checker picks it.
static void mc_point(void)
{
    if (mc_self < 0)
        return;
    mc_hand(-1);
    mc_await(mc_self);
}

void mc_yield(void)
{
    if (mc_self < 0)
        return;
    mc.thread[mc_self].yielded = true;
    mc_point();
}

static uint64_t mc_read(const void *p, unsigned bytes)
{
    uint64_t v = 0;
    memcpy(&v, p, bytes);
    return v;
}

// A value in memory changes: whoever was waiting looks again.
static void mc_write(void *p, const void *v, unsigned bytes)
{
    if (!memcmp(p, v, bytes))
        return;
    memcpy(p, v, bytes);
    for (unsigned i = 0; i < MC_THREADS; i++)
        mc.thread[i].yielded = false;
}

static void mc_flush_one(struct mc_thread *t)
{
    if (!t->buffered)
        return;
    mc_write(t->buffer[0].p, &t->buffer[0].v, t->buffer[0].bytes);
    t->buffered--;
    memmove(t->buffer, t->buffer + 1, t->buffered * sizeof t->buffer[0]);
}

static void mc_drain(void)
{
    if (mc_self < 0)
        return;
    while (mc.thread[mc_self].buffered)
        mc_flush_one(&mc.thread[mc_self]);
}

uint64_t mc_model_load(const void *p, unsigned bytes)
{
    mc_point();
    if (mc_self >= 0) {
        struct mc_thread *t = &mc.thread[mc_self];
        for (unsigned i = t->buffered; i > 0; i--) {
            if (t->buffer[i - 1].p == p)
                return t->buffer[i - 1].v;
        }
    }
    return mc_read(p, bytes);
}

void mc_model_store(void *p, unsigned bytes, uint64_t v, memory_order order)
{
    mc_point();
    if (mc_self >= 0 && mc.model->store_buffers && order != memory_order_seq_cst) {
        struct mc_thread *t = &mc.thread[mc_self];
        if (t->buffered == MC_BUFFER)
            mc_flush_one(t);
        t->buffer[t->buffered++] = (struct mc_store_entry){p, bytes, v};
        return;
    }
    mc_drain();
    mc_write(p, &v, bytes);
}

bool mc_model_cas(void *p, unsigned bytes, uint64_t *expected, uint64_t v)
{
    mc_point();
    mc_drain();
    uint64_t seen = mc_read(p, bytes);
    if (seen != *expected) {
        *expected = seen;
        return false;
    }
    mc_write(p, &v, bytes);
    return true;
}

uint64_t mc_model_rmw(void *p, unsigned bytes, int op, uint64_t v)
{
    mc_point();
    mc_drain();
    uint64_t old = mc_read(p, bytes);
    uint64_t next = op == MC_EXCHANGE ? v : op == MC_ADD ? old + v : old | v;
    mc_write(p, &next, bytes);
    return old;
}

void mc_model_fence(memory_order order)
{
    mc_point();
    if (order == memory_order_seq_cst)
        mc_drain();
}

static void *mc_body(void *arg)
{
    mc_self = (int)(intptr_t)arg;
    mc_await(mc_self);
    mc.model->thread[mc_self]();
    mc.thread[mc_self].finished = true;
    mc_hand(-1);
    return nullptr;
}

// Picks one of n alternatives, replaying the prefix of the last execution.
static unsigned mc_decide(unsigned n)
{
    if (mc.depth >= MC_DEPTH) {
        mc_fail("execution too long");
        return 0;
    }
    unsigned c = mc.depth < mc.replay ? mc.choice[mc.depth] : 0;
    mc.choice[mc.depth] = (uint16_t)c;
    mc.options[mc.depth] = (uint16_t)n;
    mc.depth++;
    return c < n ? c : 0;
}

static void mc_execute(void)
{
    const struct mc_model *m = mc.model;
    mc.depth = mc.preemptions = mc.steps = 0;
    mc.current = -1;
    mc.failed = false;
    if (m->setup)
        m->setup();
    mc.threads = 0;
    while (mc.threads < MC_THREADS && m->thread[mc.threads]) {
        struct mc_thread *t = &mc.thread[mc.threads];
        *t = (struct mc_thread){0};
        __atomic_store_n(&mc.running, -1, __ATOMIC_RELEASE);
        pthread_create(&t->pthread, nullptr, mc_body, (void *)(intptr_t)mc.threads);
        mc.threads++;
    }
    unsigned bound = m->preemptions ? m->preemptions : 3;

    for (;;) {
        // The alternatives: run a thread, or let one buffered store land.
        int pick[MC_THREADS * 2];
        unsigned n = 0;
        int cur = mc.current;
        bool cur_runs = cur >= 0 && !mc.thread[cur].finished && !mc.thread[cur].yielded;
        if (cur_runs)
            pick[n++] = cur;
        for (unsigned i = 0; i < mc.threads; i++) {
            if ((int)i != cur && !mc.thread[i].finished && !mc.thread[i].yielded &&
                (!cur_runs || mc.preemptions < bound))
                pick[n++] = (int)i;
        }
        // All of them wait: let each look again, in case one waits on what the
        // checker does not see.
        if (n == 0) {
            for (unsigned i = 0; i < mc.threads; i++) {
                if (!mc.thread[i].finished)
                    pick[n++] = (int)i;
            }
        }
        for (unsigned i = 0; i < mc.threads; i++) {
            if (mc.thread[i].buffered)
                pick[n++] = -(int)i - 1;
        }
        if (n == 0)
            break;
        int next = pick[mc_decide(n)];
        if (next < 0) {
            mc_flush_one(&mc.thread[-next - 1]);
            continue;
        }
        if (++mc.steps > MC_STEPS) {
            mc_fail("no progress");
            bound = 0;
            if (mc.steps > MC_STEPS * 2)
                abort();
        }
        if (cur_runs && next != cur)
            mc.preemptions++;
        mc.current = next;
        mc.thread[next].yielded = false;
        mc_hand(next);
        mc_await(-1);
    }
    for (unsigned i = 0; i < mc.threads; i++)
        pthread_join(mc.thread[i].pthread, nullptr);
    if (m->done)
        m->done();
}

struct mc_result mc_run(const struct mc_model *model)
{
    struct mc_result r = {0};
    mc.model = model;
    mc.replay = 0;
    mc.failure = nullptr;
    for (;;) {
        mc_execute();
        r.executions++;
        if (mc.failed) {
            r.failed = true;
            r.failure = mc.failure;
            return r;
        }
        // Backtrack to the last point with an alternative left.
        unsigned d = mc.depth;
        while (d > 0 && mc.choice[d - 1] + 1 >= mc.options[d - 1])
            d--;
        if (d == 0)
            return r;
        mc.choice[d - 1]++;
        mc.replay = d;
    }
}
