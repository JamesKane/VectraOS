// SPDX-License-Identifier: BSD-2-Clause
// The call state machine (M02-1 §4.1): who may move a call, and what that
// leaves for whoever did. All of it runs under the call's lock; `linked` changes
// only with the endpoint's held too. Apart from the locks it needs nothing, so
// the model checker runs it.
#pragma once
#include <abi/abi.h>

enum call_state : uint8_t {
    CALL_QUEUED,
    CALL_TAKEN,
    CALL_DONE,
    CALL_COLLECTED,
};

struct callstate {
    uint8_t state;
    bool linked;     // on the endpoint's queue
    bool token_live; // a token entry names it
    uint32_t status; // the outcome, set once, with DONE
};

// What the mover must now do.
#define CALL_UNLINK 1u // take it off the queue, and drop that ref
#define CALL_NOTICE 2u // post call-gone
#define CALL_ENDED 4u  // it is DONE: timer, donation, watchers
#define CALL_WAKE 8u   // the waiter's wait was claimed: finish the wake

// Claims the blocked caller's wait; true too if the call has no waiter. False if
// another has claimed it: the caller then ends the call itself.
typedef bool call_claim(void *context);

// Abandon, timeout, endpoint end and gone badge. `by_caller`: the holder of the
// call ends it, whose wait is over. `queue_held`: the endpoint's lock is.
// `may_notice`: and it is not closed.
static inline unsigned callstate_end(struct callstate *s, uint32_t status, bool by_caller,
                                     bool queue_held, bool may_notice, call_claim *claim,
                                     void *context)
{
    unsigned what = queue_held && s->linked ? CALL_UNLINK : 0;
    if (s->state >= CALL_DONE)
        return what;
    if (!by_caller) {
        if (!claim(context))
            return what;
        what |= CALL_WAKE;
    }
    if (s->state == CALL_TAKEN && s->token_live && may_notice)
        what |= CALL_NOTICE;
    s->state = CALL_DONE;
    s->status = status;
    return what | CALL_ENDED;
}

// A receiver takes a queued call; the caller of this unlinks it. False if it has
// been ended since it was chosen: an ender that could not pin the endpoint holds
// the call's lock alone, and leaves it linked.
[[nodiscard]] static inline bool callstate_take(struct callstate *s)
{
    if (s->state != CALL_QUEUED)
        return false;
    s->state = CALL_TAKEN;
    s->linked = false;
    s->token_live = true;
    return true;
}

// A reply arrives. *answer is what the server is told: VX_OK only if the caller
// will see the reply.
static inline unsigned callstate_reply(struct callstate *s, bool late, call_claim *claim,
                                       void *context, uint32_t *answer)
{
    s->token_live = false;
    *answer = VX_REVOKED;
    if (s->state != CALL_TAKEN || !claim(context))
        return 0;
    s->state = CALL_DONE;
    s->status = late ? VX_TIMED_OUT : VX_OK;
    if (!late)
        *answer = VX_OK;
    return CALL_ENDED | CALL_WAKE;
}

// The token was closed unanswered.
static inline unsigned callstate_token_closed(struct callstate *s, bool late, call_claim *claim,
                                              void *context)
{
    s->token_live = false;
    if (s->state != CALL_TAKEN || !claim(context))
        return 0;
    s->state = CALL_DONE;
    s->status = late ? VX_TIMED_OUT : VX_CANCELED;
    return CALL_ENDED | CALL_WAKE;
}

// One collector gets the outcome.
static inline bool callstate_collect(struct callstate *s)
{
    if (s->state != CALL_DONE)
        return false;
    s->state = CALL_COLLECTED;
    return true;
}
