// SPDX-License-Identifier: BSD-2-Clause
// Counter under the model checker (M02-1 §7): the status is seen with the value
// that came with it, and no wait is lost against a signal, a walk in steps or
// its deadline. The page, the post and the walk are timeline.h's; the lock and
// the waiter's side are written as counter.c has them.
#define VX_MODEL
#include <check/model.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

static bool mutate_value_first, mutate_test_first;
#define TIMELINE_MUTATE_VALUE_FIRST mutate_value_first
#include <kbase/timeline.h>
#include <kbase/waitword.h>

static bool run(const struct mc_model *m)
{
    struct mc_result r = mc_run(m);
    printf("model %s: %llu executions%s%s\n", m->name, r.executions, r.failed ? ", failed: " : "",
           r.failed ? r.failure : "");
    return !r.failed;
}

static struct timeline line;
static struct counter_page page;
static mc_u32 source;

static struct waiter {
    struct wait_link link;
    mc_u64 word;
    uint64_t value, status;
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

static bool wake(struct wait_link *link, uint64_t value, uint64_t status)
{
    struct waiter *w = CONTAINER_OF(link, struct waiter, link);
    if (!wait_claim(&w->word, mc_load(&w->word, memory_order_seq_cst), WAIT_EVENT))
        return false;
    w->value = value;
    w->status = status;
    w->woken++;
    unlink_(w);
    return true;
}

static void signal_to(uint64_t value, uint64_t status)
{
    lock();
    bool more;
    (void)timeline_post(&line, &page, value, status, 1, wake, &more);
    unlock();
    while (more) {
        lock();
        more = timeline_walk(&line, 1, wake);
        unlock();
    }
}

static void signal_ok(void)
{
    signal_to(5, VX_COUNTER_OK);
}

static void signal_on(void)
{
    signal_to(9, VX_COUNTER_NONE);
}

// Without the lock, as a program that has mapped the page.
static void reader(void)
{
    uint64_t value = mc_load(&page.value, memory_order_acquire);
    uint64_t status = mc_load(&page.status, memory_order_acquire);
    MC_ASSERT(value < 5 || status == VX_COUNTER_OK);
}

static void wait_for(struct waiter *w)
{
    bool reached;
    if (mutate_test_first) {
        lock();
        reached = timeline_reached(&line, w->link.want);
        unlock();
        lock();
    } else {
        lock();
        reached = timeline_reached(&line, w->link.want);
    }
    if (reached) {
        w->woken++;
    } else {
        list_insert_before(&line.waiters, &w->link.node);
        w->linked = true;
        wait_arm(&w->word, true);
    }
    unlock();
}

static void wait_a(void)
{
    wait_for(&waiter[0]);
}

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

static void setup(void)
{
    mc_store(&source, 0, memory_order_relaxed);
    timeline_init(&line, &page, 0);
    for (int i = 0; i < 2; i++) {
        waiter[i] = (struct waiter){.link = {.want = i ? 7 : 3}};
        mc_store(&waiter[i].word, 0, memory_order_relaxed);
    }
}

static void setup_waiting(void)
{
    setup();
    for (int i = 0; i < 2; i++) {
        list_insert_before(&line.waiters, &waiter[i].link.node);
        waiter[i].linked = true;
        mc_store(&waiter[i].word, 1 << 8 | WAIT_ARMED_CANCELLABLE, memory_order_relaxed);
    }
}

// Nobody is left asleep on a threshold that was reached.
static void check(unsigned waiters)
{
    for (unsigned i = 0; i < waiters; i++) {
        struct waiter *w = &waiter[i];
        MC_ASSERT(w->woken <= 1);
        MC_ASSERT(!w->linked || !timeline_reached(&line, w->link.want));
        MC_ASSERT(!w->linked || !w->woken);
    }
    MC_ASSERT(!line.walking && !line.again);
}

static void done_read(void) {}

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
    struct mc_model order = {.name = "counter status before value",
                             .setup = setup,
                             .thread = {signal_ok, reader},
                             .done = done_read,
                             .store_buffers = true};
    CHECK(run(&order));
    mutate_value_first = true;
    CHECK(!run(&order));
    mutate_value_first = false;

    struct mc_model lost = {.name = "counter wait against signal and timeout",
                            .setup = setup,
                            .thread = {wait_a, signal_ok, timer},
                            .done = done_one};
    CHECK(run(&lost));
    mutate_test_first = true;
    CHECK(!run(&lost));
    mutate_test_first = false;

    struct mc_model walk = {.name = "counter walk against a second signal and timeout",
                            .setup = setup_waiting,
                            .thread = {signal_ok, signal_on, timer},
                            .done = done_two,
                            .preemptions = 2};
    CHECK(run(&walk));
    return TEST_RESULT();
}
