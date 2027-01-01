// SPDX-License-Identifier: BSD-2-Clause
// The lifetime and domain-state protocols under the model checker (M01-2 §7).
#define VX_MODEL
#include <check/model.h>
#include <kbase/domstate.h>
#include <kbase/lifetime.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

static bool mutate_cputime;
#define CPUTIME_MUTATION mutate_cputime
#include <kbase/cputime.h>

// ---- one object: ended once, never reused while pinned or referenced ----

static struct lifetime object;
static int destructors, frees, users;
static bool mutate_hold, mutate_end;
static bool freed;

static void unpin(void)
{
    if (life_unpin(&object)) {
        MC_ASSERT(!users);
        freed = true;
        frees++;
    }
}

// The end's winner queues the destructor, which runs later on its own.
static mc_u32 queued_destructor;

static bool end(void)
{
    if (!mutate_end) {
        if (!life_end(&object))
            return false;
    } else {
        // Without the pin taken in the same step.
        uint64_t s = mc_load(&object.state, memory_order_relaxed);
        do {
            if (s & LIFE_DEAD)
                return false;
        } while (
            !mc_cas(&object.state, &s, s | LIFE_DEAD, memory_order_acq_rel, memory_order_relaxed));
    }
    mc_store(&queued_destructor, 1, memory_order_release);
    return true;
}

static void destructor(void)
{
    for (int turns = 0; turns < 40; turns++) {
        if (!mc_load(&queued_destructor, memory_order_acquire)) {
            mc_yield();
            continue;
        }
        MC_ASSERT(!freed);
        destructors++;
        if (!mutate_end)
            unpin(); // the end's
        return;
    }
}

static void drop(void)
{
    if (!life_drop(&object))
        return;
    (void)end();
    unpin(); // the refs' pin
}

static void setup(void)
{
    destructors = frees = users = 0;
    freed = false;
    mc_store(&queued_destructor, 0, memory_order_relaxed);
    life_init(&object, 1);
}

// Holds the first ref and closes it.
static void closer(void)
{
    drop();
}

// Looks it up by a weak reference, then tries to hold it.
static void borrower(void)
{
    if (!life_pin(&object, 1))
        return;
    users++;
    MC_ASSERT(!freed);
    bool held;
    if (mutate_hold) {
        mc_fetch_add(&object.refs, 1, memory_order_relaxed);
        held = true;
    } else {
        held = life_hold(&object);
    }
    users--;
    unpin();
    if (held) {
        MC_ASSERT(!freed); // the ref keeps the slot
        drop();
    }
}

static void destroyer(void)
{
    if (!life_pin(&object, 1))
        return;
    (void)end();
    unpin();
}

static void done(void)
{
    MC_ASSERT(destructors == 1);
    MC_ASSERT(frees == 1);
}

static bool run(const struct mc_model *m)
{
    struct mc_result r = mc_run(m);
    if (r.failed)
        printf("%s: %s (after %llu executions)\n", m->name, r.failure, r.executions);
    return !r.failed;
}

// ---- a domain: its job is queued once at a time, and it reaps once, after the
// last thread ----

static mc_u32 state, queued;
static int reaps, threads_alive, ends;
static bool mutate_pop;

static void push(void)
{
    MC_ASSERT(mc_fetch_add(&queued, 1, memory_order_release) == 0);
}

static void domain_setup(void)
{
    reaps = 0;
    mc_store(&queued, 0, memory_order_relaxed);
    threads_alive = 1;
    ends = 0;
    mc_store(&state, DOMSTATE(DOMAIN_LIVE, 1), memory_order_relaxed);
}

static void killer(void)
{
    if (domstate_kill(&state)) {
        ends++; // writes the cause and the code
        push();
    }
}

static void leaving_thread(void)
{
    threads_alive--;
    bool ended;
    bool queue = domstate_count_out(&state, &ended);
    if (ended)
        ends++;
    MC_ASSERT(ends <= 1); // one writer of why the domain ended
    if (queue)
        push();
}

static void spawner(void)
{
    if (domstate_count_in(&state)) {
        threads_alive++;
        leaving_thread();
    }
}

// The core that runs the job: takes it off the queue before the step that may
// let another queue it.
static void job(void)
{
    for (int turns = 0; turns < 40 && !reaps; turns++) {
        if (!mc_load(&queued, memory_order_acquire)) {
            mc_yield();
            continue;
        }
        enum domain_phase phase = DOMSTATE_PHASE(mc_load(&state, memory_order_acquire));
        if (phase == DOMAIN_WALKING) {
            if (!mutate_pop)
                mc_fetch_add(&queued, (uint32_t)-1, memory_order_acq_rel);
            bool on = domstate_walked(&state);
            if (mutate_pop)
                mc_fetch_add(&queued, (uint32_t)-1, memory_order_acq_rel);
            if (on)
                push();
        } else {
            MC_ASSERT(phase == DOMAIN_REAPING);
            MC_ASSERT(!threads_alive);
            mc_fetch_add(&queued, (uint32_t)-1, memory_order_acq_rel);
            reaps++;
        }
    }
}

static void domain_done(void)
{
    MC_ASSERT(reaps <= 1);
}

// ---- CPU time: a reader beside the core that stops the clock ----

static struct cputime cpu_time;
static mc_u64 ticks;

static uint64_t tick(void)
{
    return mc_fetch_add(&ticks, 1, memory_order_seq_cst);
}

static void time_setup(void)
{
    mc_store(&ticks, 1, memory_order_relaxed);
    mc_store(&cpu_time.word, 0, memory_order_relaxed);
    mc_store(&cpu_time.seen, 0, memory_order_relaxed);
    cputime_start(&cpu_time, tick());
}

static void runner(void)
{
    cputime_stop(&cpu_time, tick());
}

static void time_reader(void)
{
    uint64_t first = cputime_read(&cpu_time, tick);
    MC_ASSERT(cputime_read(&cpu_time, tick) >= first);
}

int main(void)
{
    struct mc_model lifetime = {.name = "lifetime",
                                .setup = setup,
                                .thread = {closer, borrower, destroyer, destructor},
                                .done = done};
    CHECK(run(&lifetime));
    struct mc_model holders = {.name = "lifetime, two borrowers",
                               .setup = setup,
                               .thread = {closer, borrower, borrower, destructor},
                               .done = done};
    CHECK(run(&holders));
    mutate_hold = true;
    CHECK(!run(&holders));
    mutate_hold = false;
    mutate_end = true;
    CHECK(!run(&lifetime));
    mutate_end = false;

    struct mc_model domain = {.name = "domain reap",
                              .setup = domain_setup,
                              .thread = {job, leaving_thread, killer, spawner},
                              .done = domain_done};
    CHECK(run(&domain));
    mutate_pop = true;
    CHECK(!run(&domain));
    mutate_pop = false;
    // Two killers at once: the walk still starts once.
    struct mc_model killers = {.name = "domain reap, two killers",
                               .setup = domain_setup,
                               .thread = {job, leaving_thread, killer, killer},
                               .done = domain_done};
    CHECK(run(&killers));

    struct mc_model time = {
        .name = "cpu time", .setup = time_setup, .thread = {runner, time_reader}};
    CHECK(run(&time));
    mutate_cputime = true;
    CHECK(!run(&time));
    return TEST_RESULT();
}
