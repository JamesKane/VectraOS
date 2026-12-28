// SPDX-License-Identifier: BSD-2-Clause
// Take and reply against timeout, cancel or kill, token close and endpoint end,
// and a badge's end against send and take, under the model checker (M02-1 §7).
// The state moves are callstate.h's and the wait word waitword.h's; the locks,
// refs and timer are written as ipc.c has them.
#define VX_MODEL
#include <check/model.h>
#include <rt/test.h>
#include <stdio.h>

#include <check/model.inc>

#include <kbase/callstate.h>
#include <kbase/waitword.h>

static bool mutate_no_claim, mutate_unlink_unlocked, mutate_early_unlock, mutate_timer_ref,
    mutate_no_recheck, mutate_split_withdraw, mutate_no_gone_check;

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

// ---- one call ----

static mc_u32 endpoint_lock, call_lock;
static mc_u64 wait_word;
static mc_u32 refs, in_heap, staged; // staged: the request's handle is the call's
static struct callstate call;
static bool closed, endpoint_held, token_open;
static bool endpoint_dead; // its last REPLY handle has gone: it cannot be pinned
static unsigned ended, released, notices, reply_ok, server_has_request;

static void use(void)
{
    MC_ASSERT(mc_load(&refs, memory_order_seq_cst) > 0);
}

static void drop(void)
{
    MC_ASSERT(mc_fetch_add(&refs, (uint32_t)-1, memory_order_acq_rel) > 0);
}

static bool kernel_call; // no waiter: its claim always succeeds

static bool claim(void *context)
{
    if (kernel_call)
        return true;
    bool replier = context != nullptr;
    if (replier && mutate_no_claim)
        return true;
    return wait_claim(&wait_word, mc_load(&wait_word, memory_order_seq_cst), WAIT_EVENT);
}

static void release_staged(void)
{
    if (mc_exchange(&staged, 0, memory_order_acq_rel))
        released++;
}

// As ipc.c's apply.
static void apply(unsigned what)
{
    if (what & CALL_UNLINK) {
        MC_ASSERT(endpoint_held);
        MC_ASSERT(call.linked);
        call.linked = false;
        drop();
    }
    if (what & CALL_NOTICE) {
        MC_ASSERT(endpoint_held);
        MC_ASSERT(!token_open || server_has_request); // it names a filled token
        notices++;
    }
    if (what & CALL_ENDED) {
        ended++;
        if (mc_exchange(&in_heap, 0, memory_order_acq_rel) && !mutate_timer_ref)
            drop();
        release_staged();
    }
}

// As ipc.c's end_call.
static void end_locked(uint32_t status, bool by_caller, bool queued_only)
{
    bool hold = !(by_caller && mutate_unlink_unlocked) && !endpoint_dead;
    if (hold) {
        lock(&endpoint_lock);
        endpoint_held = true;
    }
    lock(&call_lock);
    use();
    if (!queued_only || call.state == CALL_QUEUED) {
        apply(callstate_end(&call, status, by_caller, hold || mutate_unlink_unlocked,
                            hold && !closed, claim, nullptr));
    }
    unlock(&call_lock);
    if (hold) {
        endpoint_held = false;
        unlock(&endpoint_lock);
    }
}

// The server: takes, and then answers or closes the token. As ipc.c's receive,
// the call is chosen under one hold of its lock and taken under another.
static bool take(void)
{
    lock(&endpoint_lock);
    endpoint_held = true;
    bool taken = false;
    if (!closed && call.linked) {
        lock(&call_lock);
        use();
        bool chosen = call.state == CALL_QUEUED;
        if (!chosen)
            apply(CALL_UNLINK);
        unlock(&call_lock);
        if (chosen) {
            lock(&call_lock);
            use();
            if (mutate_no_recheck)
                call.state = CALL_QUEUED; // as if choose's look still held
            if (callstate_take(&call)) {
                drop(); // the queue's
                taken = true;
                token_open = true;
            } else {
                apply(CALL_UNLINK);
                unlock(&call_lock);
            }
        }
    }
    endpoint_held = false;
    unlock(&endpoint_lock);
    if (!taken)
        return false;
    if (mutate_early_unlock)
        unlock(&call_lock);
    mc_fetch_add(&refs, 1, memory_order_relaxed); // the token entry's
    if (mc_exchange(&staged, 0, memory_order_acq_rel)) {
        released++; // installed
    }
    server_has_request = 1;
    if (!mutate_early_unlock)
        unlock(&call_lock);
    return true;
}

static void server_replies(void)
{
    if (!take())
        return;
    lock(&call_lock);
    use();
    uint32_t answer;
    static int replier;
    apply(callstate_reply(&call, false, claim, &replier, &answer));
    reply_ok = answer == VX_OK;
    token_open = false;
    unlock(&call_lock);
    drop();
}

static void server_closes(void)
{
    if (!take())
        return;
    lock(&call_lock);
    use();
    apply(callstate_token_closed(&call, false, claim, nullptr));
    token_open = false;
    unlock(&call_lock);
    drop();
}

static void timer(void)
{
    // The pop: whoever turns in_heap off owns the heap's ref.
    if (!mc_exchange(&in_heap, 0, memory_order_acq_rel))
        return;
    end_locked(VX_TIMED_OUT, false, false);
    if (!mutate_timer_ref)
        drop();
}

// thread_cancel or a kill: claims the wait, and the caller then abandons.
static void cancel(void)
{
    if (!wait_claim(&wait_word, mc_load(&wait_word, memory_order_seq_cst), WAIT_CANCELED))
        return;
    end_locked(VX_CANCELED, true, false);
    drop(); // the op's
}

// The endpoint's last REPLY handle goes, and then the caller gives up.
static void abandon_unpinned(void)
{
    endpoint_dead = true;
    cancel();
}

static void destroy(void)
{
    lock(&endpoint_lock);
    endpoint_held = true;
    closed = true;
    if (call.linked) {
        lock(&call_lock);
        use();
        apply(callstate_end(&call, VX_REVOKED, false, true, false, claim, nullptr));
        unlock(&call_lock);
    }
    endpoint_held = false;
    unlock(&endpoint_lock);
}

static void setup(void)
{
    mc_store(&endpoint_lock, 0, memory_order_relaxed);
    mc_store(&call_lock, 0, memory_order_relaxed);
    mc_store(&wait_word, 1 << 8 | WAIT_ARMED_CANCELLABLE, memory_order_relaxed);
    mc_store(&refs, 3, memory_order_relaxed); // the op, the queue, the heap
    if (mutate_timer_ref)
        mc_store(&refs, 2, memory_order_relaxed);
    mc_store(&in_heap, 1, memory_order_relaxed);
    mc_store(&staged, 1, memory_order_relaxed);
    call = (struct callstate){.state = CALL_QUEUED, .linked = true};
    closed = endpoint_held = token_open = endpoint_dead = false;
    ended = released = notices = reply_ok = server_has_request = 0;
}

static void done(void)
{
    enum wait_reason why = WAIT_REASON(mc_load(&wait_word, memory_order_relaxed));
    // A call still queued when nothing else moved it: its caller gives up.
    if (why == WAIT_ARMED_CANCELLABLE) {
        mc_store(&wait_word, 1 << 8 | WAIT_CANCELED, memory_order_relaxed);
        end_locked(VX_CANCELED, true, false);
        drop();
    } else if (why == WAIT_EVENT) {
        MC_ASSERT(call.state == CALL_DONE);
        MC_ASSERT(callstate_collect(&call));
        drop(); // the op's
    }
    // An ended endpoint's destructor unlinks what an ender left.
    if (endpoint_dead && call.linked)
        destroy();
    MC_ASSERT(call.state >= CALL_DONE);
    if (reply_ok)
        MC_ASSERT(why == WAIT_EVENT && call.status == VX_OK);
    MC_ASSERT(ended == 1);
    MC_ASSERT(released == 1);
    MC_ASSERT(notices <= 1);
    MC_ASSERT(!call.linked);
    MC_ASSERT(!mc_load(&in_heap, memory_order_relaxed));
    MC_ASSERT(mc_load(&refs, memory_order_relaxed) == 0);
}

// ---- a kernel call taken back while queued (ipc_kernel_withdraw) ----

static void withdraw(void)
{
    if (mutate_split_withdraw) {
        lock(&call_lock);
        bool was_queued = call.state == CALL_QUEUED;
        unlock(&call_lock);
        if (was_queued)
            end_locked(VX_CANCELED, true, false);
    } else {
        end_locked(VX_CANCELED, true, true);
    }
}

static void withdraw_done(void)
{
    // One the server took is left for it to answer.
    if (server_has_request) {
        MC_ASSERT(call.state == CALL_DONE && call.status == VX_OK);
        MC_ASSERT(reply_ok);
    } else {
        MC_ASSERT(call.state == CALL_DONE && call.status == VX_CANCELED);
    }
    MC_ASSERT(ended == 1);
    MC_ASSERT(!call.linked);
}

// ---- a badge's end against send and take (§4.3) ----

static mc_u32 badge_lock;
static bool badge_gone, notice_linked, notice_delivered, queued_through;
static unsigned delivered_after;

static void badge_end(void)
{
    lock(&badge_lock);
    badge_gone = true;
    notice_linked = true;
    unlock(&badge_lock);
}

static void badge_send(void)
{
    lock(&badge_lock);
    if (!badge_gone)
        queued_through = true;
    unlock(&badge_lock);
}

// Two receives: notices are ahead of calls.
static void badge_receive(void)
{
    for (int i = 0; i < 2; i++) {
        lock(&badge_lock);
        if (notice_linked) {
            notice_linked = false;
            notice_delivered = true;
        } else if (queued_through) {
            queued_through = false;
            if (!badge_gone || mutate_no_gone_check)
                delivered_after += notice_delivered;
        }
        unlock(&badge_lock);
    }
}

static void badge_setup(void)
{
    mc_store(&badge_lock, 0, memory_order_relaxed);
    badge_gone = notice_linked = notice_delivered = false;
    queued_through = true; // one call already queued
    delivered_after = 0;
}

static void badge_done(void)
{
    MC_ASSERT(!delivered_after);
}

int main(void)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    struct mc_model reply = {.name = "take and reply against timeout and cancel",
                             .setup = setup,
                             .thread = {server_replies, timer, cancel},
                             .done = done,
                             .preemptions = 2};
    CHECK(run(&reply));
    struct mc_model close = {.name = "take and token close against timeout and cancel",
                             .setup = setup,
                             .thread = {server_closes, timer, cancel},
                             .done = done,
                             .preemptions = 2};
    CHECK(run(&close));
    struct mc_model end = {.name = "take and reply against endpoint end and cancel",
                           .setup = setup,
                           .thread = {server_replies, destroy, cancel},
                           .done = done,
                           .preemptions = 2};
    CHECK(run(&end));
    struct mc_model ends = {.name = "take and close against endpoint end and timeout",
                            .setup = setup,
                            .thread = {server_closes, destroy, timer},
                            .done = done,
                            .preemptions = 2};
    CHECK(run(&ends));

    // The endpoint cannot be pinned, so the call ends under its own lock alone
    // and stays linked while a receive is between its two holds.
    struct mc_model unpinned = {.name = "take against cancel with the endpoint unpinnable",
                                .setup = setup,
                                .thread = {server_replies, abandon_unpinned, timer},
                                .done = done,
                                .preemptions = 2};
    CHECK(run(&unpinned));
    mutate_no_recheck = true;
    CHECK(!run(&unpinned));
    mutate_no_recheck = false;

    struct mc_model taken_back = {.name = "take and reply against a queued-only withdraw",
                                  .setup = setup,
                                  .thread = {server_replies, withdraw},
                                  .done = withdraw_done,
                                  .preemptions = 2};
    kernel_call = true;
    CHECK(run(&taken_back));
    mutate_split_withdraw = true;
    CHECK(!run(&taken_back));
    mutate_split_withdraw = false;
    kernel_call = false;

    mutate_no_claim = true;
    CHECK(!run(&reply));
    mutate_no_claim = false;
    mutate_unlink_unlocked = true;
    CHECK(!run(&reply));
    mutate_unlink_unlocked = false;
    mutate_early_unlock = true;
    CHECK(!run(&reply));
    mutate_early_unlock = false;
    mutate_timer_ref = true;
    CHECK(!run(&reply));
    mutate_timer_ref = false;

    struct mc_model badge = {.name = "badge end against send and take",
                             .setup = badge_setup,
                             .thread = {badge_end, badge_send, badge_receive},
                             .done = badge_done};
    CHECK(run(&badge));
    mutate_no_gone_check = true;
    CHECK(!run(&badge));
    return TEST_RESULT();
}
