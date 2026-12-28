// SPDX-License-Identifier: BSD-2-Clause
// Blocking, waking and killing under the model checker (M01-4 §7).
#define VX_MODEL
#include <check/model.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

static bool mutate_serial, mutate_unread;
#define WAIT_MUTATE_SERIAL mutate_serial
#define KILL_MUTATE_UNREAD mutate_unread
#include <kbase/killmark.h>
#include <kbase/waitword.h>

static bool mutate_arm_first, mutate_check_first, mutate_enqueue_early;

static bool run(const struct mc_model *m)
{
    struct mc_result r = mc_run(m);
    printf("model %s: %llu executions%s%s\n", m->name, r.executions, r.failed ? ", failed: " : "",
           r.failed ? r.failure : "");
    return !r.failed;
}

// ---- one thread blocking, and those that would wake it ----

static mc_u32 source, deadline, on_core, kill, cancel, left;
static mc_u64 word;
// Under the source's and the deadline's locks.
static bool linked, ended, signaled, in_heap;
static int woken, enqueued;
static bool timed, cancellable;

static void lock(mc_u32 *l)
{
    while (mc_exchange(l, 1, memory_order_acquire))
        mc_yield();
}

static void unlock(mc_u32 *l)
{
    // seq_cst so that the checker cannot hold it in a buffer for ever while
    // another thread spins.
    mc_store(l, 0, memory_order_seq_cst);
}

static void enqueue(void)
{
    // Only when the core that held it has made its last write to it.
    MC_ASSERT(mc_load(&left, memory_order_relaxed));
    enqueued++;
}

// The winner's duties. `held`: it has the source's lock.
static void finish_wake(bool held)
{
    woken++;
    if (in_heap) {
        lock(&deadline);
        in_heap = false;
        unlock(&deadline);
    }
    if (linked) {
        if (!held)
            lock(&source);
        linked = false;
        if (!held)
            unlock(&source);
    }
    if (on_core_make_ready(&on_core) || mutate_enqueue_early)
        enqueue();
}

static void leave(void)
{
    mc_store(&left, 1, memory_order_relaxed);
    if (on_core_leave(&on_core) && !mutate_enqueue_early)
        enqueue();
}

// One wait, to the point where the core leaves the thread. The word it armed,
// or 0 if there was nothing to wait for.
static uint64_t block(void)
{
    mc_store(&left, 0, memory_order_relaxed);
    mc_store(&on_core, ON_CORE, memory_order_relaxed);
    lock(&source);
    // What it waits for has happened: the source is checked under its lock.
    if (ended || signaled) {
        unlock(&source);
        woken++; // never blocked: it has its answer
        enqueued++;
        return 0;
    }
    if (mutate_check_first && mc_load(&kill, memory_order_seq_cst)) {
    }
    bool killed_before = mc_load(&kill, memory_order_seq_cst);
    uint64_t armed = 0;
    if (mutate_arm_first)
        armed = wait_arm(&word, cancellable);
    linked = true;
    if (timed) {
        lock(&deadline);
        in_heap = true;
        unlock(&deadline);
    }
    if (!mutate_arm_first)
        armed = wait_arm(&word, cancellable);
    unlock(&source);
    bool killed = mutate_check_first ? killed_before : mc_load(&kill, memory_order_seq_cst);
    if (killed || (cancellable && mc_load(&cancel, memory_order_seq_cst))) {
        if (wait_claim(&word, armed, killed ? WAIT_KILLED : WAIT_CANCELED))
            finish_wake(false);
    }
    leave();
    return armed;
}

static void one_wait(void)
{
    block();
}

static void event(void)
{
    lock(&source);
    signaled = true;
    if (linked) {
        uint64_t seen = mc_load(&word, memory_order_relaxed);
        if (wait_claim(&word, seen, WAIT_EVENT))
            finish_wake(true);
    }
    unlock(&source);
}

static void source_end(void)
{
    lock(&source);
    ended = true;
    if (linked) {
        uint64_t seen = mc_load(&word, memory_order_relaxed);
        if (wait_claim(&word, seen, WAIT_SOURCE_ENDED))
            finish_wake(true);
    }
    unlock(&source);
}

static void timer(void)
{
    bool won = false;
    lock(&deadline);
    if (in_heap) {
        uint64_t seen = mc_load(&word, memory_order_relaxed);
        won = wait_claim(&word, seen, WAIT_TIMEOUT);
    }
    unlock(&deadline);
    if (won)
        finish_wake(false);
}

static void canceller(void)
{
    mc_store(&cancel, 1, memory_order_seq_cst);
    if (wait_claim_marked(&word, &cancel, WAIT_CANCELED))
        finish_wake(false);
}

static void killer(void)
{
    mc_store(&kill, 1, memory_order_seq_cst);
    if (wait_claim_marked(&word, &kill, WAIT_KILLED))
        finish_wake(false);
}

static void setup(void)
{
    mc_store(&source, 0, memory_order_relaxed);
    mc_store(&deadline, 0, memory_order_relaxed);
    mc_store(&on_core, ON_CORE, memory_order_relaxed);
    mc_store(&kill, 0, memory_order_relaxed);
    mc_store(&cancel, 0, memory_order_relaxed);
    mc_store(&left, 0, memory_order_relaxed);
    mc_store(&word, 0, memory_order_relaxed);
    linked = ended = signaled = in_heap = false;
    woken = enqueued = 0;
}

// Woken once, made ready once, and on no queue any more.
static void done(void)
{
    MC_ASSERT(woken == 1);
    MC_ASSERT(enqueued == 1);
    MC_ASSERT(!linked && !in_heap);
}

// ---- two waits in a row: a wake meant for the first must not hit the second ----

static mc_u32 rounds;

static void two_waits(void)
{
    for (uint32_t round = 0; round < 2; round++) {
        signaled = false; // the last round's is used up
        uint64_t armed = block();
        while (enqueued <= (int)round)
            mc_yield(); // until some core runs it again
        // It takes a canceled outcome's mark, once.
        if (armed && WAIT_REASON(mc_load(&word, memory_order_seq_cst)) == WAIT_CANCELED)
            MC_ASSERT(mc_exchange(&cancel, 0, memory_order_seq_cst) == 1);
        mc_store(&rounds, round + 1, memory_order_seq_cst);
    }
}

static void events_until_done(void)
{
    while (mc_load(&rounds, memory_order_seq_cst) < 2) {
        event();
        mc_yield();
    }
}

static void two_setup(void)
{
    setup();
    mc_store(&rounds, 0, memory_order_relaxed);
}

// ---- kill against the scheduler's moves ----

enum { CREATED, READY, RUNNING, THROTTLED, EXITED };
#define NO_QUEUE 0

static mc_u32 state, queued, run_lock;
static int finished, kicked;
static bool heap_node;

static void end(void)
{
    mc_store(&state, EXITED, memory_order_seq_cst);
    finished++;
}

// Under the run lock: as enqueue() in sched.c.
static void queue(void)
{
    lock(&run_lock);
    mc_store(&queued, 1, memory_order_seq_cst);
    if (kill_marked(&kill)) {
        mc_store(&queued, NO_QUEUE, memory_order_relaxed);
        end();
    }
    unlock(&run_lock);
}

static void starter(void)
{
    uint32_t created = CREATED;
    if (mc_cas(&state, &created, READY, memory_order_seq_cst, memory_order_seq_cst))
        queue();
}

// A core that takes it from the list and runs it.
static void picker(void)
{
    bool got = false;
    lock(&run_lock);
    uint32_t ready = READY;
    if (mc_load(&queued, memory_order_relaxed) != NO_QUEUE) {
        mc_store(&queued, NO_QUEUE, memory_order_seq_cst);
        got = mc_cas(&state, &ready, RUNNING, memory_order_seq_cst, memory_order_seq_cst);
    }
    unlock(&run_lock);
    if (got && kill_marked(&kill))
        end();
}

// The running thread's core puts it in the deadline heap.
static void throttler(void)
{
    mc_store(&state, THROTTLED, memory_order_seq_cst);
    lock(&deadline);
    heap_node = true;
    unlock(&deadline);
    if (kill_marked(&kill)) {
        lock(&deadline);
        bool took = heap_node;
        heap_node = false;
        unlock(&deadline);
        if (took)
            end();
    }
}

// As thread_kill().
static void kill_it(void)
{
    uint32_t s = kill_mark(&kill, &state);
    if (s == CREATED) {
        uint32_t created = CREATED;
        if (mc_cas(&state, &created, EXITED, memory_order_seq_cst, memory_order_seq_cst))
            finished++;
    } else if (s == READY) {
        if (mc_load(&queued, memory_order_seq_cst) == NO_QUEUE)
            return; // whoever queues or picked it reads the mark
        lock(&run_lock);
        uint32_t ready = READY;
        if (mc_load(&queued, memory_order_relaxed) != NO_QUEUE &&
            mc_cas(&state, &ready, EXITED, memory_order_seq_cst, memory_order_seq_cst)) {
            mc_store(&queued, NO_QUEUE, memory_order_relaxed);
            finished++;
        }
        unlock(&run_lock);
    } else if (s == RUNNING) {
        kicked++; // its core ends it at the next entry
    } else if (s == THROTTLED) {
        lock(&deadline);
        bool took = heap_node;
        heap_node = false;
        unlock(&deadline);
        if (took)
            end();
    }
}

static void kill_setup(uint32_t from)
{
    mc_store(&kill, 0, memory_order_relaxed);
    mc_store(&queued, from == READY, memory_order_relaxed);
    mc_store(&run_lock, 0, memory_order_relaxed);
    mc_store(&deadline, 0, memory_order_relaxed);
    mc_store(&state, from, memory_order_relaxed);
    finished = kicked = 0;
    heap_node = false;
}

static void from_created(void)
{
    kill_setup(CREATED);
}

static void from_ready(void)
{
    kill_setup(READY);
}

static void from_running(void)
{
    kill_setup(RUNNING);
}

// Ended once; or running, with its core told.
static void kill_done(void)
{
    bool running = mc_load(&state, memory_order_relaxed) == RUNNING;
    MC_ASSERT(finished == !running);
    MC_ASSERT(!running || kicked);
}

int main(void)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    const struct {
        const char *name;
        void (*waker)(void), (*other)(void);
        bool timed, cancellable;
    } races[] = {
        {"block against event", event, nullptr, false, false},
        {"block against timer and event", timer, event, true, false},
        {"block against cancel and event", canceller, event, false, true},
        {"block against kill and event", killer, event, false, false},
        {"block against kill alone", killer, nullptr, false, false},
        {"block against the source's end", source_end, nullptr, false, false},
        {"block against kill and cancel", killer, canceller, false, true},
    };
    for (size_t i = 0; i < sizeof races / sizeof *races; i++) {
        timed = races[i].timed;
        cancellable = races[i].cancellable;
        struct mc_model m = {.name = races[i].name,
                             .setup = setup,
                             .thread = {one_wait, races[i].waker, races[i].other},
                             .done = done,
                             .store_buffers = !races[i].timed && !races[i].other,
                             .preemptions = 2};
        CHECK(run(&m));
    }

    timed = false;
    cancellable = true;
    struct mc_model again = {.name = "two waits against cancel",
                             .setup = two_setup,
                             .thread = {two_waits, canceller, events_until_done},
                             .preemptions = 2};
    CHECK(run(&again));
    mutate_serial = true;
    CHECK(!run(&again));
    mutate_serial = false;

    cancellable = false;
    struct mc_model lost = {.name = "mutated block against kill",
                            .setup = setup,
                            .thread = {one_wait, killer},
                            .done = done};
    mutate_check_first = true;
    CHECK(!run(&lost));
    mutate_check_first = false;
    struct mc_model early = {.name = "mutated block against event",
                             .setup = setup,
                             .thread = {one_wait, event},
                             .done = done};
    mutate_enqueue_early = true;
    CHECK(!run(&early));
    mutate_enqueue_early = false;
    // Only a waker that takes no lock of the source can see it armed too soon.
    // The deadline's lock is a step between arming and the last queue.
    mutate_arm_first = timed = true;
    CHECK(!run(&lost));
    mutate_arm_first = timed = false;

    struct mc_model kills[] = {
        {.name = "kill a created thread",
         .setup = from_created,
         .thread = {kill_it, starter, picker},
         .done = kill_done,
         .store_buffers = true},
        {.name = "kill a ready thread",
         .setup = from_ready,
         .thread = {kill_it, picker},
         .done = kill_done,
         .store_buffers = true},
        {.name = "kill while throttling",
         .setup = from_running,
         .thread = {kill_it, throttler},
         .done = kill_done,
         .store_buffers = true},
    };
    for (size_t i = 0; i < sizeof kills / sizeof *kills; i++)
        CHECK(run(&kills[i]));
    mutate_unread = true;
    CHECK(!run(&kills[0]));
    CHECK(!run(&kills[2]));
    return TEST_RESULT();
}
