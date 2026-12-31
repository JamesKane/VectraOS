// SPDX-License-Identifier: BSD-2-Clause
// LeaseModel (kernel §4.4): severing in steps against a second end and against
// derives from the leases it is taking apart, under the model checker. The tree
// is leasetree.h's; the lock is written as lease.c has it.
#define VX_MODEL
#include <check/model.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

static bool mutate_any_state;
#define LEASE_MUTATE_ANY_STATE mutate_any_state
#include <kbase/leasetree.h>

static mc_u32 word;

static struct leasenode root, a, b, late[2];
static uint32_t late_status[2];
static int cleared_times[5];

static void lock(void)
{
    while (mc_exchange(&word, 1, memory_order_acquire))
        mc_yield();
}

static void unlock(void)
{
    mc_store(&word, 0, memory_order_seq_cst);
}

static int index_of(const struct leasenode *n)
{
    return n == &root ? 0 : n == &a ? 1 : n == &b ? 2 : n == &late[0] ? 3 : 4;
}

static void sever(struct leasenode *n)
{
    enum lease_step step;
    do {
        struct leasenode *cleared;
        lock();
        step = leasenode_sever(n, &cleared);
        if (cleared && step != LEASE_STEP_HELD)
            cleared_times[index_of(cleared)]++;
        unlock();
        if (step == LEASE_STEP_HELD)
            mc_yield();
    } while (step == LEASE_STEP_MORE || step == LEASE_STEP_HELD);
    lock();
    MC_ASSERT(n->state == LEASE_CLEAR && list_empty(&n->children));
    unlock();
}

static void end_a(void)
{
    sever(&a);
}

// A window of b's going.
static void release(void)
{
    lock();
    MC_ASSERT(b.state != LEASE_CLEAR);
    b.holds--;
    unlock();
}

static struct list_node telling;

// The first end of a, then the job that tells what is below it.
static void quiesce_a(void)
{
    lock();
    if (a.state == LEASE_HELD) {
        a.state = LEASE_QUIESCING;
        leasenode_queue(&telling, &a);
    }
    unlock();
    bool more;
    do {
        struct leasenode *told;
        lock();
        more = leasenode_tell(&telling, &told);
        unlock();
    } while (more);
}

static void derive(int i, struct leasenode *from)
{
    lock();
    late_status[i] = leasenode_derive(from, &late[i], 1);
    unlock();
}

static void derive_from_a(void)
{
    derive(0, &a);
}

static void derive_from_b(void)
{
    derive(1, &b);
}

// root holds 8 vectors, a has 4 of them, b has 2 of a's.
static void setup(void)
{
    mc_store(&word, 0, memory_order_relaxed);
    leasenode_init(&root, 8);
    list_init(&telling);
    MC_ASSERT(leasenode_derive(&root, &a, 4) == VX_OK);
    MC_ASSERT(leasenode_derive(&a, &b, 2) == VX_OK);
    late[0] = late[1] = (struct leasenode){0};
    late_status[0] = late_status[1] = VX_INVALID;
    for (int i = 0; i < 5; i++)
        cleared_times[i] = 0;
}

static void setup_held(void)
{
    setup();
    b.holds = 1;
}

// The subtree is clear, each lease of it once, nothing is left linked and every
// vector is back.
static void done(void)
{
    MC_ASSERT(a.state == LEASE_CLEAR && b.state == LEASE_CLEAR);
    MC_ASSERT(list_empty(&root.children) && list_empty(&a.children) && list_empty(&b.children));
    MC_ASSERT(root.vectors == 8);
    MC_ASSERT(cleared_times[1] == 1 && cleared_times[2] == 1);
    for (int i = 0; i < 2; i++)
        if (late_status[i] == VX_OK)
            MC_ASSERT(late[i].state == LEASE_CLEAR && cleared_times[3 + i] == 1);
}

// Everything below a quiescing lease has heard, and nothing was made of it
// after.
static void done_telling(void)
{
    MC_ASSERT(a.state == LEASE_QUIESCING && b.state == LEASE_QUIESCING);
    MC_ASSERT(list_empty(&telling) && list_empty(&a.children) && list_empty(&b.children));
    for (int i = 0; i < 2; i++)
        if (late_status[i] == VX_OK)
            MC_ASSERT(late[i].state == LEASE_QUIESCING);
}

static void done_ended(void)
{
    done();
    MC_ASSERT(list_empty(&telling));
}

static bool run(const struct mc_model *m)
{
    struct mc_result r = mc_run(m);
    printf("model %s: %llu executions%s%s\n", m->name, r.executions, r.failed ? ", failed: " : "",
           r.failed ? r.failure : "");
    return !r.failed;
}

int main(void)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    struct mc_model derives = {.name = "sever against two derives",
                               .setup = setup,
                               .thread = {end_a, derive_from_a, derive_from_b},
                               .done = done,
                               .preemptions = 3};
    CHECK(run(&derives));
    mutate_any_state = true;
    CHECK(!run(&derives));
    mutate_any_state = false;

    struct mc_model twice = {.name = "two severers and a derive",
                             .setup = setup,
                             .thread = {end_a, end_a, derive_from_b},
                             .done = done,
                             .preemptions = 3};
    CHECK(run(&twice));

    struct mc_model held = {.name = "sever against a resource going",
                            .setup = setup_held,
                            .thread = {end_a, release, derive_from_b},
                            .done = done,
                            .preemptions = 2};
    CHECK(run(&held));

    struct mc_model told = {.name = "quiesce against two derives",
                            .setup = setup,
                            .thread = {quiesce_a, derive_from_a, derive_from_b},
                            .done = done_telling,
                            .preemptions = 3};
    CHECK(run(&told));

    struct mc_model both = {.name = "quiesce against sever and a derive",
                            .setup = setup,
                            .thread = {quiesce_a, end_a, derive_from_b},
                            .done = done_ended,
                            .preemptions = 3};
    CHECK(run(&both));
    return TEST_RESULT();
}
