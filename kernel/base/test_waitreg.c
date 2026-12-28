// SPDX-License-Identifier: BSD-2-Clause
// Three protocols of M02-1 §7 under the model checker: a Wait_Set registration
// against its source's death and a wait; a walk node that is never on two
// queues; and address wait against wake. waitset.c, signal.c and addr.c are
// written over locks the checker does not see, so their protocols are written
// here as those files have them; the walk is raise.h's, the lifetime and the
// wait word are the kernel's.
#define VX_MODEL
#include <check/model.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

static bool mutate_unlocked_level, mutate_walk_twice, mutate_test_first;
#define RAISE_MUTATE_WALK_TWICE mutate_walk_twice
#include <kbase/lifetime.h>
#include <kbase/raise.h>
#include <kbase/waitword.h>

static bool run(const struct mc_model *m)
{
    struct mc_result r = mc_run(m);
    printf("model %s: %llu executions%s%s\n", m->name, r.executions, r.failed ? ", failed: " : "",
           r.failed ? r.failure : "");
    return !r.failed;
}

static void lock(mc_u32 *l)
{
    while (mc_exchange(l, 1, memory_order_acquire))
        mc_yield();
}

static void unlock(mc_u32 *l)
{
    mc_store(l, 0, memory_order_seq_cst);
}

static uint32_t get(mc_u32 *v)
{
    return mc_load(v, memory_order_seq_cst);
}

static void set(mc_u32 *v, uint32_t to)
{
    mc_store(v, to, memory_order_seq_cst);
}

static void add(mc_u32 *v, int by)
{
    mc_fetch_add(v, (uint32_t)by, memory_order_seq_cst);
}

// ---- a registration: one source, one set, one slot ----

static mc_u32 source_lock, set_lock;
static mc_u32 pins, linked, gone, used, generation, level, armed, freed, ended;

static void source_lock_take(void)
{
    MC_ASSERT(get(&pins)); // the source's slot is still its own
    lock(&source_lock);
}

// Under the set's lock.
static void wake_set(void)
{
    if (get(&armed))
        set(&armed, 0);
}

// signal_raise, and source_changed, by a caller with the source pinned.
static void change(void)
{
    source_lock_take();
    if (!get(&ended) && get(&linked)) {
        if (!mutate_unlocked_level)
            lock(&set_lock);
        set(&level, 1);
        wake_set();
        if (!mutate_unlocked_level)
            unlock(&set_lock);
    }
    unlock(&source_lock);
    add(&pins, -1); // the caller's
}

// waitset_wait's first half.
static void set_wait(void)
{
    lock(&set_lock);
    if (!(get(&used) && (get(&gone) || get(&level))))
        set(&armed, 1);
    unlock(&set_lock);
}

// remove_slot: by unwatch, and by the set's destructor.
static void remove_(void)
{
    lock(&set_lock);
    if (!get(&used)) {
        unlock(&set_lock);
        return;
    }
    if (get(&gone)) {
        set(&used, 0);
        add(&generation, 1);
        unlock(&set_lock);
        add(&freed, 1);
        return;
    }
    add(&pins, 1); // the second pin, from the registration's
    uint32_t was = get(&generation);
    unlock(&set_lock);

    bool mine = false, unlinked = false;
    source_lock_take();
    lock(&set_lock);
    if (get(&generation) == was) {
        if (!get(&gone)) {
            set(&linked, 0);
            unlinked = true;
        }
        set(&used, 0);
        add(&generation, 1);
        mine = true;
    }
    unlock(&set_lock);
    unlock(&source_lock);
    if (mine)
        add(&freed, 1);
    if (unlinked)
        add(&pins, -1);
    add(&pins, -1);
}

// The source's end: its destructor runs source_end, then its pin goes.
static void source_death(void)
{
    source_lock_take();
    set(&ended, 1);
    if (get(&linked)) {
        lock(&set_lock);
        set(&gone, 1);
        set(&level, 0);
        set(&linked, 0);
        wake_set();
        unlock(&set_lock);
        add(&pins, -1);
    }
    unlock(&source_lock);
    add(&pins, -1);
}

static void reg_setup(void)
{
    set(&source_lock, 0);
    set(&set_lock, 0);
    set(&pins, 2); // a holder's, and the registration's
    set(&linked, 1);
    set(&used, 1);
    set(&gone, 0);
    set(&generation, 0);
    set(&level, 0);
    set(&armed, 0);
    set(&freed, 0);
    set(&ended, 0);
}

// With a caller of change() that has the source pinned.
static void reg_setup_changing(void)
{
    reg_setup();
    set(&pins, 3);
}

static void reg_done(void)
{
    // No waiter sleeps on a registration that is ready.
    MC_ASSERT(!(get(&armed) && get(&used) && (get(&level) || get(&gone))));
    MC_ASSERT(get(&freed) == !get(&used)); // once
    MC_ASSERT(get(&linked) <= get(&used));
    MC_ASSERT(get(&pins) == !get(&ended) + get(&linked));
}

// ---- a walk node: raises against the last close ----

static struct raise raise;
static struct lifetime object;
static mc_u32 signal_lock, queued, raisers_left;
static int frees;

static struct wait_link never[3]; // waiters whose bits nobody raises

static bool wake_none(struct wait_link *w, uint64_t got)
{
    (void)w;
    (void)got;
    return false;
}

static void unpin(void)
{
    if (life_unpin(&object))
        frees++;
}

static void push(void)
{
    MC_ASSERT(mc_fetch_add(&queued, 1, memory_order_seq_cst) == 0);
}

// signal_raise, by a caller with the signal pinned.
static void raise_(uint64_t bits)
{
    if (life_pin(&object, 1)) {
        lock(&signal_lock);
        if (!life_dead(&object) && raise_post(&raise, bits, 1, wake_none)) {
            life_wait_pin(&object);
            push();
        }
        unlock(&signal_lock);
        unpin();
    }
    add(&raisers_left, -1);
}

// The second comes while the walk the first left may still be queued.
static void raise_twice(void)
{
    raise_(1);
    raise_(2);
}

// The last handle goes: the object ends, and its destructor runs.
static void last_close(void)
{
    if (!life_drop(&object))
        return;
    MC_ASSERT(life_end(&object));
    unpin(); // the refs'
    lock(&signal_lock);
    for (int i = 0; i < 3; i++)
        list_remove(&never[i].node); // woken with REVOKED
    unlock(&signal_lock);
    unpin(); // the destructor's
}

// The core the node is queued on.
static void worker(void)
{
    for (;;) {
        if (!get(&queued)) {
            if (!get(&raisers_left) && !get(&queued))
                return;
            mc_yield();
            continue;
        }
        add(&queued, -1); // popped before the step
        bool more = false;
        lock(&signal_lock);
        if (life_dead(&object))
            raise_stop(&raise);
        else
            more = raise_walk(&raise, 1, wake_none);
        unlock(&signal_lock);
        if (more)
            push();
        else
            unpin();
    }
}

static void walk_setup(void)
{
    set(&signal_lock, 0);
    set(&queued, 0);
    set(&raisers_left, 2);
    frees = 0;
    life_init(&object, 1);
    raise_init(&raise);
    for (int i = 0; i < 3; i++) {
        never[i] = (struct wait_link){.want = 4};
        list_insert_before(&raise.waiters, &never[i].node);
    }
}

static void walk_done(void)
{
    MC_ASSERT(!get(&queued) && !raise.walking);
    MC_ASSERT(frees == 1);
}

// ---- address wait against wake ----

static struct list_node bucket;
static mc_u32 bucket_lock, word;
static uint64_t arrivals;

static struct waiter {
    struct wait_link link;
    mc_u64 word;
    uint64_t arrival;
    int woken;
    bool linked;
} waiter[2];

static void unlink_(struct waiter *w)
{
    list_remove(&w->link.node);
    w->linked = false;
}

static void addr_wait(struct waiter *w)
{
    uint32_t seen = 0;
    if (mutate_test_first)
        seen = get(&word); // before the bucket is held
    lock(&bucket_lock);
    if (!mutate_test_first)
        seen = get(&word);
    if (!seen) {
        w->arrival = ++arrivals;
        list_insert_before(&bucket, &w->link.node);
        w->linked = true;
        wait_arm(&w->word, true);
    }
    unlock(&bucket_lock);
}

static void addr_wait_a(void)
{
    addr_wait(&waiter[0]);
}

static void addr_wait_b(void)
{
    addr_wait(&waiter[1]);
}

// The program changes the word, then wakes: one node a step, with a cursor.
static void addr_wake(void)
{
    set(&word, 1);
    lock(&bucket_lock);
    uint64_t limit = arrivals;
    unlock(&bucket_lock);
    struct wait_link cursor = {.cursor = true};
    bool walking = false, done = false;
    while (!done) {
        lock(&bucket_lock);
        struct list_node *at = bucket.next;
        if (walking) {
            at = cursor.node.next;
            list_remove(&cursor.node);
            walking = false;
        }
        done = true;
        for (unsigned n = 1; at != &bucket; n--) {
            if (!n) {
                list_insert_before(at, &cursor.node);
                walking = true;
                done = false;
                break;
            }
            struct waiter *w =
                CONTAINER_OF(CONTAINER_OF(at, struct wait_link, node), struct waiter, link);
            at = at->next;
            if (w->arrival > limit)
                break;
            if (wait_claim(&w->word, mc_load(&w->word, memory_order_seq_cst), WAIT_EVENT)) {
                w->woken++;
                unlink_(w);
            }
        }
        unlock(&bucket_lock);
    }
}

static void addr_timer(void)
{
    struct waiter *w = &waiter[0];
    if (wait_claim(&w->word, mc_load(&w->word, memory_order_seq_cst), WAIT_TIMEOUT)) {
        lock(&bucket_lock);
        w->woken++;
        unlink_(w);
        unlock(&bucket_lock);
    }
}

static void addr_setup(void)
{
    set(&bucket_lock, 0);
    set(&word, 0);
    arrivals = 0;
    list_init(&bucket);
    for (int i = 0; i < 2; i++) {
        waiter[i] = (struct waiter){0};
        mc_store(&waiter[i].word, 0, memory_order_relaxed);
    }
}

// Everyone who saw the old value was woken, once, and the cursor is out.
static void addr_done(void)
{
    MC_ASSERT(list_empty(&bucket));
    MC_ASSERT(waiter[0].woken <= 1 && waiter[1].woken <= 1);
}

int main(void)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    struct mc_model changed = {.name = "registration: change against wait and source end",
                               .setup = reg_setup_changing,
                               .thread = {set_wait, change, source_death},
                               .done = reg_done,
                               .preemptions = 2};
    CHECK(run(&changed));
    struct mc_model level_ = {.name = "registration: change against wait",
                              .setup = reg_setup_changing,
                              .thread = {set_wait, change},
                              .done = reg_done};
    CHECK(run(&level_));
    mutate_unlocked_level = true;
    CHECK(!run(&level_));
    mutate_unlocked_level = false;
    struct mc_model removal = {.name = "registration: remove, source end and set end",
                               .setup = reg_setup,
                               .thread = {remove_, source_death, remove_},
                               .done = reg_done,
                               .preemptions = 2};
    CHECK(run(&removal));

    struct mc_model walk = {.name = "walk node: raises against the last close",
                            .setup = walk_setup,
                            .thread = {raise_twice, last_close, worker},
                            .done = walk_done,
                            .preemptions = 2};
    CHECK(run(&walk));
    mutate_walk_twice = true;
    CHECK(!run(&walk));
    mutate_walk_twice = false;

    struct mc_model address = {.name = "two address waits against a wake in steps",
                               .setup = addr_setup,
                               .thread = {addr_wait_a, addr_wait_b, addr_wake},
                               .done = addr_done,
                               .preemptions = 2};
    CHECK(run(&address));
    struct mc_model timed = {.name = "address wait against wake and timeout",
                             .setup = addr_setup,
                             .thread = {addr_wait_a, addr_wake, addr_timer},
                             .done = addr_done,
                             .preemptions = 2};
    CHECK(run(&timed));
    struct mc_model address_one = {.name = "address wait against wake",
                                   .setup = addr_setup,
                                   .thread = {addr_wait_a, addr_wake},
                                   .done = addr_done};
    CHECK(run(&address_one));
    mutate_test_first = true;
    CHECK(!run(&address_one));
    return TEST_RESULT();
}
