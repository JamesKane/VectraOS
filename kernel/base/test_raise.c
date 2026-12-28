// SPDX-License-Identifier: BSD-2-Clause
// Signal raise against wait, timeout and a second raise while a walk is pending,
// under the model checker (M02-1 §7). The walk is raise.h's and the wait word
// waitword.h's; the lock and the waiter's side are written as signal.c has them.
#define VX_MODEL
#include <check/model.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

static bool mutate_clear_first, mutate_test_first;
#define RAISE_MUTATE_CLEAR_FIRST mutate_clear_first
#include <kbase/raise.h>
#include <kbase/waitword.h>

static bool run(const struct mc_model *m)
{
    struct mc_result r = mc_run(m);
    printf("model %s: %llu executions%s%s\n", m->name, r.executions, r.failed ? ", failed: " : "",
           r.failed ? r.failure : "");
    return !r.failed;
}

static struct raise signal_;
static mc_u32 source;

static struct waiter {
    struct wait_link link;
    mc_u64 word;
    uint64_t got;
    int woken;
    bool linked;
} waiter[2];

static void lock(void)
{
    while (mc_exchange(&source, 1, memory_order_acquire))
        mc_yield();
}

static void unlock(void)
{
    mc_store(&source, 0, memory_order_seq_cst);
}

static void unlink_(struct waiter *w)
{
    list_remove(&w->link.node);
    w->linked = false;
}

static bool wake(struct wait_link *link, uint64_t got)
{
    struct waiter *w = CONTAINER_OF(link, struct waiter, link);
    if (!wait_claim(&w->word, mc_load(&w->word, memory_order_seq_cst), WAIT_EVENT))
        return false;
    w->got = got;
    w->woken++;
    unlink_(w);
    return true;
}

static void wait_for(struct waiter *w)
{
    uint64_t got = 0;
    if (mutate_test_first) {
        // The condition looked at before the lock is held.
        lock();
        got = raise_take(&signal_, w->link.want);
        unlock();
        lock();
    } else {
        lock();
        got = raise_take(&signal_, w->link.want);
    }
    if (got) {
        w->got = got;
        w->woken++;
    } else {
        list_insert_before(&signal_.waiters, &w->link.node);
        w->linked = true;
        wait_arm(&w->word, true);
    }
    unlock();
}

static void wait_a(void)
{
    wait_for(&waiter[0]);
}

static void wait_b(void)
{
    wait_for(&waiter[1]);
}

// A raise, one waiter a step, and the steps of the walk it left.
static void raise_and_walk(uint64_t bits)
{
    lock();
    bool more = raise_post(&signal_, bits, 1, wake);
    unlock();
    while (more) {
        lock();
        more = raise_walk(&signal_, 1, wake);
        unlock();
    }
}

static void raise_both(void)
{
    raise_and_walk(3);
}

static void raise_two(void)
{
    raise_and_walk(2);
}

static void raise_one(void)
{
    raise_and_walk(1);
}

// The deadline claims without the signal's lock, then unlinks under it.
static void timer(void)
{
    struct waiter *w = &waiter[0];
    if (wait_claim(&w->word, mc_load(&w->word, memory_order_seq_cst), WAIT_TIMEOUT)) {
        lock();
        w->woken++;
        unlink_(w);
        unlock();
    }
}

static uint64_t raised;

static void setup(void)
{
    mc_store(&source, 0, memory_order_relaxed);
    raise_init(&signal_);
    for (int i = 0; i < 2; i++) {
        waiter[i] = (struct waiter){.link = {.want = i ? 2 : 1}};
        mc_store(&waiter[i].word, 0, memory_order_relaxed);
    }
}

// Both already waiting, the second wanting what the first does too.
static void setup_waiting(void)
{
    setup();
    waiter[1].link.want = 3;
    for (int i = 0; i < 2; i++) {
        list_insert_before(&signal_.waiters, &waiter[i].link.node);
        waiter[i].linked = true;
        mc_store(&waiter[i].word, 1 << 8 | WAIT_ARMED_CANCELLABLE, memory_order_relaxed);
    }
}

// No bit lost or given twice, no waiter left asleep on a bit, no walk left.
static void check(unsigned waiters)
{
    uint64_t a = waiter[0].got, b = waiter[1].got;
    MC_ASSERT(!(a & b));
    MC_ASSERT((a | b | signal_.bits) == raised);
    MC_ASSERT(!((a | b) & signal_.bits));
    for (unsigned i = 0; i < waiters; i++) {
        struct waiter *w = &waiter[i];
        MC_ASSERT(w->woken == !w->linked);
        MC_ASSERT(w->woken <= 1);
        if (w->linked)
            MC_ASSERT(!(signal_.bits & w->link.want));
    }
    MC_ASSERT(!signal_.walking && !signal_.again);
}

static void done_one(void)
{
    check(1);
}

static void done_two(void)
{
    check(2);
}

int main(void)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    struct mc_model lost = {.name = "raise against wait",
                            .setup = setup,
                            .thread = {wait_a, raise_one},
                            .done = done_one};
    raised = 1;
    CHECK(run(&lost));
    mutate_test_first = true;
    CHECK(!run(&lost));
    mutate_test_first = false;

    struct mc_model timeout = {.name = "raise against wait and timeout",
                               .setup = setup,
                               .thread = {wait_a, raise_one, timer},
                               .done = done_one,
                               .preemptions = 3};
    CHECK(run(&timeout));
    mutate_clear_first = true;
    CHECK(!run(&timeout));
    mutate_clear_first = false;

    struct mc_model walk = {.name = "two raises and a pending walk against timeout",
                            .setup = setup_waiting,
                            .thread = {raise_two, raise_one, timer},
                            .done = done_two,
                            .preemptions = 3};
    raised = 3;
    CHECK(run(&walk));

    struct mc_model both = {.name = "raise against two waits",
                            .setup = setup,
                            .thread = {wait_a, wait_b, raise_both},
                            .done = done_two,
                            .preemptions = 2};
    CHECK(run(&both));
    return TEST_RESULT();
}
