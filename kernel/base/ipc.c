// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/donate.h>
#include <kbase/ipc.h>
#include <rt/panic.h>
#include <rt/string.h>

#define CALL_OF_QUEUED(n) CONTAINER_OF(n, struct ipc_call, queued)
#define NOTICE_OF(n) CONTAINER_OF(n, struct notice, node)

// What a locked section lets go of: no ref is dropped under an endpoint or call
// lock, since a drop can end an object and take rank 50 (M02-1 §4.1). Sized for
// what one pass of a recv may end and then take, within a frame of the stack.
struct drops {
    unsigned refs, stages, finished;
    struct object *ref[3 * RECV_REMOVES + 2];
    struct staged staged[VX_MSG_HANDLES * RECV_REMOVES];
    struct ipc_call *done[RECV_REMOVES]; // each with a ref
    struct notice *notice;               // thrown away by a destructor
};

static void drops_init(struct drops *d)
{
    d->refs = d->stages = d->finished = 0;
    d->notice = nullptr;
}

// ---- handles in a message (M02-1 §4.2) ----

static void counted(const struct staged *s, int delta)
{
    const struct kind_ops *ops = object_ops(s->object->kind);
    // A domain's MANAGE is carried only from a known sender.
    if (ops->entry && (s->from || s->object->kind != VX_KIND_DOMAIN))
        ops->entry(s->object, s->from, s->kind, s->rights, delta);
}

// Takes a ref on o, and the count. `from` is the sending domain, or null.
static bool stage(struct staged *s, struct object *o, uint32_t rights, uint16_t kind,
                  struct object *from)
{
    if (!object_hold(o))
        return false;
    *s = (struct staged){.object = o, .rights = rights, .kind = kind};
    if (o->kind == VX_KIND_DOMAIN && from && object_hold(from))
        s->from = from;
    counted(s, 1);
    return true;
}

// No lock held.
static void staged_release(struct staged *s)
{
    if (!s->object)
        return;
    counted(s, -1);
    object_drop(s->object);
    if (s->from)
        object_drop(s->from);
    s->object = nullptr;
}

static void release_all(struct staged s[VX_MSG_HANDLES])
{
    for (unsigned i = 0; i < VX_MSG_HANDLES; i++)
        staged_release(&s[i]);
}

// Into slots reserved before, so that it cannot fail for want of one. A closed
// table drops them.
static void install(struct domain *d, struct vx_msg *m, struct staged s[VX_MSG_HANDLES],
                    const uint32_t slot[])
{
    for (unsigned i = 0; i < m->handles; i++) {
        uint64_t value = 0;
        // The staged ref keeps the object while the entry takes its own.
        if (object_hold(s[i].object))
            handle_fill(&d->handles, slot[i], s[i].object, s[i].kind, s[i].rights, &value);
        else
            handle_unreserve(&d->handles, 1, &slot[i]);
        m->word[m->words - m->handles + i] = value;
        staged_release(&s[i]);
    }
}

static void lose_handles(struct vx_msg *m, struct staged s[VX_MSG_HANDLES])
{
    for (unsigned i = 0; i < m->handles; i++)
        m->word[m->words - m->handles + i] = 0;
    release_all(s);
}

// Copies a user's message once, checks it and stages its handles. On failure
// nothing is held.
static uint32_t take_message(struct domain *d, uint64_t va, struct vx_msg *m,
                             struct staged s[VX_MSG_HANDLES])
{
    memset(s, 0, VX_MSG_HANDLES * sizeof *s);
    if (va % 8)
        return VX_INVALID;
    uint32_t status = space_copy_in(&d->space, m, va, sizeof *m);
    if (status != VX_OK)
        return status;
    if (m->words > VX_MSG_WORDS || m->handles > VX_MSG_HANDLES || m->handles > m->words)
        return VX_INVALID;
    memset(&m->word[m->words], 0, (VX_MSG_WORDS - m->words) * sizeof m->word[0]);
    for (unsigned i = 0; i < m->handles && status == VX_OK; i++) {
        uint64_t *word = &m->word[m->words - m->handles + i];
        PINNED p = {0};
        status = handle_get(&d->handles, *word, UINT32_MAX, &p);
        if (status == VX_OK && !(p.rights & VX_R_GRANT))
            status = VX_NO_RIGHTS;
        if (status == VX_OK && !stage(&s[i], p.object, p.rights, p.kind, &d->object))
            status = VX_REVOKED;
        *word = 0;
    }
    if (status != VX_OK)
        release_all(s);
    return status;
}

// The header and `words` words, nothing else (M01-1 §3.2).
static size_t message_bytes(const struct vx_msg *m)
{
    return offsetof(struct vx_msg, word) + m->words * sizeof m->word[0];
}

// ---- the locked halves ----

static void put_ref(struct drops *d, struct object *o)
{
    d->ref[d->refs++] = o;
}

// No lock held.
static void dispose(struct drops *d)
{
    for (unsigned i = 0; i < d->finished; i++) {
        struct ipc_call *c = d->done[i];
        // DONE is entered once, and nothing writes the message after it: a
        // kernel call has no collector.
        c->ops->done(c, c->s.status, &c->msg);
        object_drop(&c->object);
    }
    for (unsigned i = 0; i < d->stages; i++)
        staged_release(&d->staged[i]);
    if (d->notice)
        d->notice->release(d->notice);
    for (unsigned i = 0; i < d->refs; i++)
        object_drop(d->ref[i]);
    drops_init(d);
}

static void staged_out(struct ipc_call *c, struct drops *d)
{
    for (unsigned i = 0; i < VX_MSG_HANDLES; i++) {
        if (c->staged[i].object)
            d->staged[d->stages++] = c->staged[i];
        c->staged[i].object = nullptr;
    }
}

// The endpoint's lock held. Wakes one armed receiver.
static void wake_receiver(struct endpoint *e)
{
    for (struct list_node *n = e->receivers.next, *next; n != &e->receivers; n = next) {
        next = n->next;
        sched_hint(true);
        bool woken = wait_wake(wait_thread(n), WAIT_EVENT, 0, 0);
        sched_hint(false);
        if (woken)
            return;
    }
}

static bool queued(const struct endpoint *e)
{
    return !list_empty(&e->notices) || !list_empty(&e->calls);
}

// The endpoint's lock held and it is not closed.
static void link_notice(struct endpoint *e, struct notice *n)
{
    n->linked = true;
    list_insert_before(&e->notices, &n->node);
    source_changed(&e->object);
    wake_receiver(e);
}

static bool claim_waiter(void *context)
{
    struct ipc_call *c = context;
    return !c->waiter || wait_claim_serial(c->waiter, c->serial, WAIT_EVENT);
}

static bool expired(const struct ipc_call *c)
{
    return c->deadline && c->deadline <= machine_now();
}

static void release_call_notice(struct notice *n)
{
    object_drop(&CONTAINER_OF(n, struct ipc_call, notice)->object);
}

// Does what a move of the state left to do. The call is locked, and so is `e`
// if what says UNLINK or NOTICE.
static void apply(struct endpoint *e, struct ipc_call *c, unsigned what, struct drops *d)
{
    if (what & CALL_UNLINK) {
        list_remove(&c->queued);
        c->s.linked = false;
        put_ref(d, &c->object);
    }
    if (what & CALL_NOTICE && object_hold(&c->object)) {
        c->notice = (struct notice){.tag = VX_TAG_CALL_GONE,
                                    .words = 1,
                                    .cookie = c->cookie,
                                    .word = {c->token},
                                    .release = release_call_notice};
        link_notice(e, &c->notice);
    }
    if (what & CALL_ENDED) {
        // A finished call is never held until its deadline.
        if (timer_cancel(&c->timer))
            put_ref(d, &c->object);
        staged_out(c, d);
        if (c->waiter) {
            // The donation goes before the caller is woken.
            donate_end(c->waiter);
            if (what & CALL_WAKE) {
                // A fault call: what ended it is applied to the waiter, and its
                // hold on the call goes.
                if (c->ops && c->ops->wake)
                    c->ops->wake(c, c->waiter);
                if (c->waiter->fault == c) {
                    c->waiter->fault = nullptr;
                    put_ref(d, &c->object);
                }
                sched_hint(true);
                wait_finish(c->waiter, true);
                sched_hint(false);
            }
            c->waiter = nullptr;
        }
        source_changed(&c->object);
        if (c->ops && c->ops->done && object_hold(&c->object))
            d->done[d->finished++] = c;
    }
    if (what & CALL_UNLINK)
        source_changed(&e->object);
}

// Ends a call from outside its endpoint's lock: abandon and timeout. With
// `queued_only`, one that a receiver has taken is left alone.
static void end_call(struct ipc_call *c, uint32_t status, bool by_caller, bool queued_only,
                     struct drops *d)
{
    // Endpoint, then call. One that has ended cannot be pinned: its destructor
    // unlinks what is left.
    struct endpoint *e = (struct endpoint *)object_pin(c->endpoint);
    if (e)
        lock_acquire(&e->lock);
    lock_acquire(&c->lock);
    if (!queued_only || c->s.state == CALL_QUEUED) {
        unsigned what = callstate_end(&c->s, expired(c) ? VX_TIMED_OUT : status, by_caller, e,
                                      e && !e->closed, claim_waiter, c);
        apply(e, c, what, d);
    }
    lock_release(&c->lock);
    if (e) {
        lock_release(&e->lock);
        object_unpin(&e->object);
    }
}

// The holder of the call lets it go: the sync caller's op, or the PendingCall
// entry. Its ref is the caller's still.
static void discard(struct ipc_call *c)
{
    struct drops d;
    drops_init(&d);
    bool live;
    {
        // A call that has ended and left its queue has nothing for end_call to
        // do, and most have: the endpoint is not pinned and locked for them.
        LOCKED(&c->lock);
        live = c->s.state < CALL_DONE || c->s.linked;
    }
    if (live)
        end_call(c, VX_CANCELED, true, false, &d);
    {
        // A reply nobody will collect: its handles go.
        LOCKED(&c->lock);
        if (callstate_collect(&c->s)) {
            staged_out(c, &d);
            source_changed(&c->object);
        }
    }
    dispose(&d);
}

static void token_closed(struct ipc_call *c)
{
    struct drops d;
    drops_init(&d);
    {
        LOCKED(&c->lock);
        apply(nullptr, c, callstate_token_closed(&c->s, expired(c), claim_waiter, c), &d);
    }
    dispose(&d);
}

// The timer popped: what heap membership held is ours.
static void call_expired(struct timer *t)
{
    struct ipc_call *c = CONTAINER_OF(t, struct ipc_call, timer);
    struct drops d;
    drops_init(&d);
    end_call(c, VX_TIMED_OUT, false, false, &d);
    dispose(&d);
    object_drop(&c->object);
}

// ---- send ----

static uint32_t call_new(struct account *payer, struct ipc_call **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_PENDING, payer, &o);
    if (status != VX_OK)
        return status;
    struct ipc_call *c = (struct ipc_call *)o;
    c->lock = (struct lock)LOCK_INIT(RANK_CALL);
    c->timer.kind = TIMER_CALL;
    watchers_init(&c->watchers);
    *out = c;
    return VX_OK;
}

// What a call is sent to: the endpoint pinned, and the badge's part.
static uint32_t resolve(struct object *to, struct ipc_call *c, struct endpoint **e,
                        struct badge **b)
{
    *b = nullptr;
    if (to->kind == VX_KIND_BADGE) {
        *b = (struct badge *)to;
        c->badge = object_weak(to);
        c->cookie = (*b)->cookie;
        *e = (struct endpoint *)object_pin((*b)->endpoint);
        if (!*e)
            return VX_REVOKED;
    } else {
        *e = (struct endpoint *)to;
        life_wait_pin(&to->life); // the caller has it pinned
    }
    c->endpoint = object_weak(&(*e)->object);
    return VX_OK;
}

// Both locks held and the call not yet findable: links it and starts its
// deadline. VX_REVOKED for a closed endpoint or a gone badge.
static uint32_t link_call(struct endpoint *e, const struct badge *b, struct ipc_call *c,
                          uint64_t leeway)
{
    if (e->closed || life_dead(&e->object.life) || (b && b->gone))
        return VX_REVOKED;
    if (!object_hold(&c->object))
        panic("ipc: a new call's ref");
    c->s.linked = true;
    list_insert_before(&e->calls, &c->queued);
    if (c->deadline) {
        if (!object_hold(&c->object))
            panic("ipc: a new call's ref");
        timer_arm(&c->timer, c->deadline, leeway);
    }
    source_changed(&e->object);
    wake_receiver(e);
    return VX_OK;
}

static void fill_call(struct ipc_call *c, const struct vx_msg *msg,
                      const struct staged s[VX_MSG_HANDLES], uint64_t deadline)
{
    c->msg = *msg;
    memcpy(c->staged, s, VX_MSG_HANDLES * sizeof *s);
    c->deadline = deadline;
    c->priority = atomic_load(&sched_current()->priority);
}

uint32_t ipc_send_wait(struct object *to, uint64_t msg_va, uint64_t out_va, uint64_t deadline,
                       uint64_t leeway)
{
    struct thread *t = sched_current();
    struct domain *domain = t->domain;
    struct vx_msg msg;
    struct staged s[VX_MSG_HANDLES];
    uint32_t status = take_message(domain, msg_va, &msg, s);
    if (status != VX_OK)
        return status;
    struct ipc_call *c = nullptr;
    struct endpoint *e = nullptr;
    struct badge *b = nullptr;
    if (out_va % 8)
        status = VX_INVALID;
    else
        status = space_prepare(&domain->space, out_va, sizeof(struct vx_msg));
    if (status == VX_OK && deadline == 1)
        status = VX_INVALID;
    if (status == VX_OK && atomic_exchange(&t->cancel, 0))
        status = VX_CANCELED;
    if (status == VX_OK && deadline && deadline <= machine_now())
        status = VX_TIMED_OUT;
    if (status == VX_OK)
        status = call_new(domain->account, &c);
    if (status == VX_OK)
        status = resolve(to, c, &e, &b);
    if (status != VX_OK) {
        release_all(s);
        if (c)
            object_drop(&c->object);
        return status;
    }
    fill_call(c, &msg, s, deadline);
    lock_acquire(&e->lock);
    lock_acquire(&c->lock);
    sched_about_to_block(true);
    status = link_call(e, b, c, leeway);
    sched_about_to_block(false);
    if (status != VX_OK) {
        memset(c->staged, 0, sizeof c->staged);
        lock_release(&c->lock);
        lock_release(&e->lock);
        object_unpin(&e->object);
        release_all(s);
        object_drop(&c->object);
        return status;
    }
    c->waiter = t;
    t->op.call = c; // the first ref is the op's
    lock_release(&e->lock);
    // The call lock is held until the wait is armed: nobody ends it before.
    thread_block(&(struct wait_args){.lock = &c->lock,
                                     .source = &c->object,
                                     .outcome = OUTCOME_REWIND,
                                     .cancellable = true,
                                     .serial = &c->serial});
    object_unpin(&e->object);
    return WAIT_BLOCKED;
}

uint32_t ipc_call_start(struct object *to, uint64_t msg_va, uint64_t deadline, uint64_t *pending)
{
    struct domain *domain = sched_current()->domain;
    struct vx_msg msg;
    struct staged s[VX_MSG_HANDLES];
    uint32_t status = take_message(domain, msg_va, &msg, s);
    if (status != VX_OK)
        return status;
    struct ipc_call *c = nullptr;
    struct endpoint *e = nullptr;
    struct badge *b = nullptr;
    uint32_t slot = 0;
    if (deadline == 1)
        status = VX_INVALID;
    if (status == VX_OK)
        status = handle_reserve(&domain->handles, 1, &slot);
    if (status == VX_OK) {
        status = call_new(domain->account, &c);
        if (status == VX_OK)
            status = resolve(to, c, &e, &b);
        if (status == VX_OK) {
            fill_call(c, &msg, s, deadline);
            LOCKED(&e->lock);
            LOCKED(&c->lock);
            status = link_call(e, b, c, 0);
            if (status != VX_OK)
                memset(c->staged, 0, sizeof c->staged);
        }
        if (status != VX_OK)
            handle_unreserve(&domain->handles, 1, &slot);
    }
    if (e)
        object_unpin(&e->object);
    if (status != VX_OK) {
        release_all(s);
        if (c)
            object_drop(&c->object);
        return status;
    }
    // The entry takes the first ref.
    return handle_fill(&domain->handles, slot, &c->object, VX_KIND_PENDING, VX_R_INSPECT, pending);
}

// ---- collect ----

// Moves the outcome out of a DONE call, once. False if it is not to be had.
static bool collect(struct ipc_call *c, struct vx_msg *msg, struct staged s[VX_MSG_HANDLES],
                    uint32_t *status)
{
    LOCKED(&c->lock);
    if (!callstate_collect(&c->s))
        return false;
    *status = c->s.status;
    *msg = c->msg;
    memcpy(s, c->staged, VX_MSG_HANDLES * sizeof *s);
    memset(c->staged, 0, sizeof c->staged);
    source_changed(&c->object);
    return true;
}

// Reserves, installs and writes a reply through the output's pins.
static uint32_t deliver_reply(const struct user_pins *out, struct vx_msg *msg,
                              struct staged s[VX_MSG_HANDLES])
{
    struct domain *domain = sched_current()->domain;
    uint32_t slot[VX_MSG_HANDLES];
    if (msg->handles) {
        uint32_t status = handle_reserve(&domain->handles, msg->handles, slot);
        if (status != VX_OK) {
            release_all(s);
            return status;
        }
        install(domain, msg, s, slot);
    }
    space_pins_write(out, 0, msg, message_bytes(msg));
    return VX_OK;
}

// Takes the outcome of the woken caller's call and writes its reply. An output
// page that has gone loses the reply and closes its handles (M01-1 §3.2).
uint32_t ipc_collect(struct thread *t)
{
    struct ipc_call *c = t->op.call;
    struct user_pins out = {};
    uint32_t lost = VX_OK;
    bool replied;
    {
        LOCKED(&c->lock);
        replied = c->s.state == CALL_DONE && c->s.status == VX_OK;
    }
    // A call that failed writes nothing, and needs no page.
    if (replied) {
        lost = space_pin(&t->domain->space, t->op.arg[2], sizeof(struct vx_msg), &out);
        if (lost == WAIT_BLOCKED)
            return lost;
    }
    struct vx_msg msg;
    struct staged s[VX_MSG_HANDLES];
    uint32_t status = VX_REVOKED;
    if (collect(c, &msg, s, &status)) {
        if (status == VX_OK && lost == VX_OK) {
            status = deliver_reply(&out, &msg, s);
        } else {
            release_all(s);
            if (status == VX_OK)
                status = lost;
        }
    }
    space_unpin(&out);
    return status;
}

uint32_t ipc_call_result(struct ipc_call *c, uint64_t out_va)
{
    struct domain *domain = sched_current()->domain;
    if (out_va % 8)
        return VX_INVALID;
    struct user_pins out;
    uint32_t status = space_pin(&domain->space, out_va, sizeof(struct vx_msg), &out);
    if (status != VX_OK)
        return status;
    bool late;
    {
        LOCKED(&c->lock);
        late = c->s.state < CALL_DONE && expired(c);
    }
    if (late) {
        struct drops d;
        drops_init(&d);
        end_call(c, VX_TIMED_OUT, false, false, &d);
        dispose(&d);
    }
    struct vx_msg msg;
    struct staged s[VX_MSG_HANDLES];
    if (!collect(c, &msg, s, &status)) {
        space_unpin(&out); // no frame stays pinned under no one
        LOCKED(&c->lock);
        return c->s.state == CALL_COLLECTED ? VX_REVOKED : VX_WOULD_BLOCK;
    }
    if (status == VX_OK)
        status = deliver_reply(&out, &msg, s);
    else
        release_all(s);
    space_unpin(&out);
    object_end(&c->object); // once, then REVOKED
    return status;
}

void ipc_call_cancel(struct ipc_call *c)
{
    struct drops d;
    drops_init(&d);
    end_call(c, VX_CANCELED, true, false, &d);
    dispose(&d);
}

// ---- receive ----

static void pass_duty(struct weak w);

// The endpoint's lock held. A queued call's badge is gone.
static bool badge_gone(const struct ipc_call *c)
{
    if (!c->badge.kind)
        return false;
    struct badge *b = (struct badge *)object_pin(c->badge);
    if (!b)
        return true;
    bool gone = b->gone;
    object_unpin(&b->object);
    return gone;
}

uint32_t ipc_recv_buffer(uint64_t out_va)
{
    if (out_va % 8)
        return VX_INVALID;
    return space_prepare(&sched_current()->domain->space, out_va, sizeof(struct vx_received));
}

static void write_received(const struct user_pins *out, const struct vx_received *r)
{
    space_pins_write(out, 0, r, offsetof(struct vx_received, msg) + message_bytes(&r->msg));
}

// The oldest of the highest priority among the first RECV_SCAN, after ending
// those that may not be delivered. The endpoint's lock held.
static struct ipc_call *choose(struct endpoint *e, struct drops *d)
{
    struct ipc_call *best = nullptr;
    unsigned looked = 0, removed = 0;
    for (struct list_node *n = e->calls.next, *next;
         n != &e->calls && looked < RECV_SCAN && removed < RECV_REMOVES; n = next, looked++) {
        next = n->next;
        struct ipc_call *c = CALL_OF_QUEUED(n);
        LOCKED(&c->lock);
        bool late = expired(c), gone = badge_gone(c);
        if (c->s.state != CALL_QUEUED || late || gone) {
            unsigned what = callstate_end(&c->s, late ? VX_TIMED_OUT : VX_REVOKED, false, true,
                                          true, claim_waiter, c);
            apply(e, c, what, d);
            removed++;
        } else if (!best || c->priority > best->priority) {
            best = c;
        }
    }
    return best;
}

// The receive, its output pinned.
static uint32_t receive(struct endpoint *e, const struct user_pins *out, uint64_t deadline,
                        uint64_t leeway)
{
    struct thread *t = sched_current();
    struct domain *domain = t->domain;
    uint32_t status = VX_OK;
    // One slot for the token, and up to three for handles.
    uint32_t slot[1 + VX_MSG_HANDLES];
    unsigned slots = 0;
    uint32_t short_of = handle_reserve(&domain->handles, 1, slot);
    if (short_of == VX_OK) {
        slots = 1;
        while (slots < 1 + VX_MSG_HANDLES &&
               handle_reserve(&domain->handles, 1, &slot[slots]) == VX_OK)
            slots++;
    }
    struct drops d;
    drops_init(&d);
    struct vx_received r = {0};
    struct notice *n = nullptr;
    struct ipc_call *c = nullptr;
    lock_acquire(&e->lock);
    if (e->closed || life_dead(&e->object.life)) {
        status = VX_REVOKED;
    } else if (!list_empty(&e->notices)) {
        n = NOTICE_OF(e->notices.next);
        list_remove(&n->node);
        n->linked = false;
        r.flags = VX_RECEIVED_KERNEL;
        r.cookie = n->cookie;
        r.msg.tag = n->tag;
        r.msg.words = n->words;
        memcpy(r.msg.word, n->word, n->words * sizeof n->word[0]);
        source_changed(&e->object);
        if (queued(e))
            wake_receiver(e);
    } else if (!(c = choose(e, &d))) {
        if (!list_empty(&e->calls)) {
            status = WAIT_RESTART;
        } else if ((status = wait_check(deadline, true)) == VX_OK) {
            t->op.receiving = object_weak(&e->object);
            thread_block(&(struct wait_args){.list = &e->receivers,
                                             .lock = &e->lock,
                                             .source = &e->object,
                                             .deadline = deadline,
                                             .leeway = leeway,
                                             .outcome = OUTCOME_REWIND,
                                             .cancellable = true});
            handle_unreserve(&domain->handles, slots, slot);
            dispose(&d);
            return WAIT_BLOCKED;
        }
    } else if (short_of != VX_OK) {
        status = short_of; // the call stays
        c = nullptr;
    }
    if (!c) {
        lock_release(&e->lock);
        handle_unreserve(&domain->handles, slots, slot);
        dispose(&d);
        if (!n)
            return status;
        write_received(out, &r);
        n->release(n);
        return VX_OK;
    }

    // Taken. The endpoint lock goes; the call's is kept until the refs have
    // moved, the token is filled and the donation is linked.
    // choose() looked under a hold of the call's lock that it has dropped.
    lock_acquire(&c->lock);
    if (!callstate_take(&c->s)) {
        apply(e, c, CALL_UNLINK, &d); // it is over: off the queue, and choose again
        lock_release(&c->lock);
        lock_release(&e->lock);
        handle_unreserve(&domain->handles, slots, slot);
        dispose(&d);
        return WAIT_RESTART;
    }
    list_remove(&c->queued);
    put_ref(&d, &c->object);
    source_changed(&e->object);
    if (queued(e))
        wake_receiver(e);
    lock_release(&e->lock);
    struct staged s[VX_MSG_HANDLES];
    memcpy(s, c->staged, sizeof s);
    memset(c->staged, 0, sizeof c->staged);
    r.msg = c->msg;
    r.cookie = c->cookie;
    r.flags = (c->badge.kind ? VX_RECEIVED_BADGE : 0) | (c->ops ? VX_RECEIVED_KERNEL : 0);
    c->holder = object_weak(&t->object);
    if (!object_hold(&c->object))
        panic("ipc: a taken call's ref");
    bool filled = handle_fill_quiet(&domain->handles, slot[0], &c->object, VX_KIND_REPLY, 0,
                                    &r.token) == VX_OK;
    c->token = r.token;
    if (filled && c->waiter) {
        uint64_t word = mc_load(&c->waiter->wait_word, memory_order_seq_cst);
        if (WAIT_SERIAL(word) == c->serial && wait_armed(word))
            donate_begin(c->waiter, t);
    }
    lock_release(&c->lock);

    if (!filled) {
        // This domain is being reaped: as if the token had been closed.
        release_all(s);
        handle_unreserve(&domain->handles, slots - 1, slot + 1);
        token_closed(c);
        object_drop(&c->object); // the entry's, never made
        dispose(&d);
        return VX_REVOKED;
    }
    dispose(&d);
    unsigned used = 0;
    if (r.msg.handles > slots - 1) {
        r.flags |= VX_RECEIVED_HANDLES_LOST;
        lose_handles(&r.msg, s);
    } else {
        used = r.msg.handles;
        install(domain, &r.msg, s, slot + 1);
    }
    handle_unreserve(&domain->handles, slots - 1 - used, slot + 1 + used);
    write_received(out, &r);
    return VX_OK;
}

uint32_t ipc_recv(struct endpoint *e, uint64_t out_va, uint64_t deadline, uint64_t leeway)
{
    if (out_va % 8)
        return VX_INVALID;
    // Before a message is taken: it cannot be lost to the mapping changing.
    struct user_pins out;
    uint32_t status =
        space_pin(&sched_current()->domain->space, out_va, sizeof(struct vx_received), &out);
    if (status != VX_OK) {
        // Another receiver takes what this one does not, a sleep on a pager
        // included.
        pass_duty(object_weak(&e->object));
        return status;
    }
    status = receive(e, &out, deadline, leeway);
    space_unpin(&out);
    return status;
}

// A receiver that was woken may not take what woke it: another is woken while
// something is queued.
static void pass_duty(struct weak w)
{
    struct endpoint *e = (struct endpoint *)object_pin(w);
    if (!e)
        return;
    {
        LOCKED(&e->lock);
        if (!e->closed && queued(e))
            wake_receiver(e);
    }
    object_unpin(&e->object);
}

// ---- reply ----

uint32_t ipc_reply(struct ipc_call *c, uint64_t token, uint64_t msg_va, bool then_recv)
{
    struct domain *domain = sched_current()->domain;
    struct vx_msg msg;
    struct staged s[VX_MSG_HANDLES];
    uint32_t status = take_message(domain, msg_va, &msg, s);
    if (status != VX_OK)
        return status;
    if (c->ops && c->ops->verdict && (status = c->ops->verdict(&msg)) != VX_OK) {
        release_all(s);
        return status;
    }
    struct drops d;
    drops_init(&d);
    {
        LOCKED(&c->lock);
        unsigned what = callstate_reply(&c->s, expired(c), claim_waiter, c, &status);
        // A verdict is applied before the waiter runs.
        if (status == VX_OK && c->ops && c->ops->wake)
            c->msg = msg;
        // Only the caller's wake: not what dispose() wakes below.
        sched_about_to_block(then_recv);
        apply(nullptr, c, what, &d);
        sched_about_to_block(false);
        // In place before the caller, woken above, can take the lock to look.
        if (status == VX_OK) {
            c->msg = msg;
            memcpy(c->staged, s, sizeof s);
        }
    }
    handle_close(&domain->handles, token); // consumed
    if (status != VX_OK)
        release_all(s);
    dispose(&d);
    return status;
}

void ipc_release_op(struct thread *t)
{
    struct op *op = &t->op;
    // A fault call whose thread is ending.
    if (t->fault) {
        struct ipc_call *c = t->fault;
        t->fault = nullptr;
        discard(c);
        object_drop(&c->object);
    }
    if (op->call) {
        struct ipc_call *c = op->call;
        op->call = nullptr;
        discard(c);
        object_drop(&c->object);
    }
    if (op->receiving.kind) {
        struct weak w = op->receiving;
        op->receiving = (struct weak){0};
        pass_duty(w);
    }
}

// ---- kernel-originated (the fault, pager and watch slices) ----

bool endpoint_post(struct endpoint *e, struct notice *n)
{
    LOCKED(&e->lock);
    if (e->closed || life_dead(&e->object.life))
        return false;
    link_notice(e, n);
    return true;
}

static uint32_t kernel_call(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                            struct account *payer, const struct ipc_kernel_ops *ops,
                            const uint64_t context[4], struct object *give, uint32_t give_rights,
                            struct ipc_call **held)
{
    struct ipc_call *c;
    uint32_t status = call_new(payer, &c);
    if (status != VX_OK)
        return status;
    c->msg = *msg;
    c->ops = ops;
    c->cookie = cookie;
    c->endpoint = object_weak(&e->object);
    memcpy(c->context, context, sizeof c->context);
    if (give) {
        c->msg.handles = 1;
        if (!stage(&c->staged[0], give, give_rights, give->kind, nullptr)) {
            object_drop(&c->object);
            return VX_REVOKED;
        }
    }
    {
        LOCKED(&e->lock);
        LOCKED(&c->lock);
        status = link_call(e, nullptr, c, 0);
    }
    if (status != VX_OK)
        release_all(c->staged);
    if (status == VX_OK && held)
        *held = c; // the first ref is the caller's
    else
        object_drop(&c->object);
    return status;
}

uint32_t ipc_fault_call(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                        const struct ipc_kernel_ops *ops, const uint64_t context[4],
                        struct object *give, uint32_t give_rights)
{
    struct thread *t = sched_current();
    struct ipc_call *c;
    uint32_t status = call_new(t->domain->account, &c);
    if (status != VX_OK)
        return status;
    c->msg = *msg;
    c->msg.handles = 1;
    c->ops = ops;
    c->cookie = cookie;
    c->priority = atomic_load(&t->priority);
    c->endpoint = object_weak(&e->object);
    memcpy(c->context, context, sizeof c->context);
    if (!stage(&c->staged[0], give, give_rights, give->kind, nullptr)) {
        object_drop(&c->object);
        return VX_REVOKED;
    }
    lock_acquire(&e->lock);
    lock_acquire(&c->lock);
    sched_about_to_block(true);
    status = link_call(e, nullptr, c, 0);
    sched_about_to_block(false);
    if (status != VX_OK) {
        lock_release(&c->lock);
        lock_release(&e->lock);
        release_all(c->staged);
        object_drop(&c->object);
        return status;
    }
    c->waiter = t;
    t->fault = c; // the first ref is the thread's
    lock_release(&e->lock);
    // As a sync call: nobody ends it before the wait is armed.
    thread_block(&(struct wait_args){
        .lock = &c->lock, .source = &c->object, .outcome = OUTCOME_NONE, .serial = &c->serial});
    return WAIT_BLOCKED;
}

uint32_t ipc_kernel_call(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                         struct account *payer, const struct ipc_kernel_ops *ops,
                         const uint64_t context[4], struct object *give, uint32_t give_rights)
{
    return kernel_call(e, cookie, msg, payer, ops, context, give, give_rights, nullptr);
}

uint32_t ipc_kernel_request(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                            struct account *payer, const struct ipc_kernel_ops *ops,
                            const uint64_t context[4], struct ipc_call **held)
{
    return kernel_call(e, cookie, msg, payer, ops, context, nullptr, 0, held);
}

void ipc_kernel_withdraw(struct ipc_call *c, bool queued_only)
{
    struct drops d;
    drops_init(&d);
    end_call(c, VX_CANCELED, true, queued_only, &d);
    dispose(&d);
}

// ---- the objects ----

uint32_t endpoint_new(struct account *payer, struct endpoint **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_ENDPOINT, payer, &o);
    if (status != VX_OK)
        return status;
    struct endpoint *e = (struct endpoint *)o;
    e->lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    list_init(&e->notices);
    list_init(&e->calls);
    list_init(&e->receivers);
    watchers_init(&e->watchers);
    *out = e;
    return VX_OK;
}

// Unlinks one notice, else ends one call. False when there is neither.
static bool destroy_one(struct endpoint *e)
{
    struct drops d;
    drops_init(&d);
    bool found = true;
    {
        LOCKED(&e->lock);
        e->closed = true;
        if (!list_empty(&e->notices)) {
            d.notice = NOTICE_OF(e->notices.next);
            list_remove(&d.notice->node);
            d.notice->linked = false;
        } else if (!list_empty(&e->calls)) {
            struct ipc_call *c = CALL_OF_QUEUED(e->calls.next);
            LOCKED(&c->lock);
            apply(e, c,
                  callstate_end(&c->s, expired(c) ? VX_TIMED_OUT : VX_REVOKED, false, true, false,
                                claim_waiter, c),
                  &d);
        } else {
            found = false;
        }
    }
    dispose(&d);
    return found;
}

// One step: ENDPOINT_STEP notices and calls, then receivers.
static enum job_result destroy_endpoint(struct object *o)
{
    struct endpoint *e = (struct endpoint *)o;
    for (unsigned n = 0; n < ENDPOINT_STEP; n++) {
        if (!destroy_one(e)) {
            bool more;
            {
                LOCKED(&e->lock);
                more = wait_end_list(&e->receivers, ENDPOINT_STEP);
            }
            if (more)
                return JOB_AGAIN;
            source_end(o);
            return JOB_DESTROYED;
        }
    }
    return JOB_AGAIN;
}

static void endpoint_entry(struct object *o, struct object *owner, uint16_t entry_kind,
                           uint32_t rights, int delta)
{
    (void)owner;
    (void)entry_kind;
    struct endpoint *e = (struct endpoint *)o;
    if (!(rights & VX_R_ENDPOINT_REPLY))
        return;
    if (delta > 0)
        atomic_fetch_add(&e->repliers, 1);
    else if (atomic_fetch_sub(&e->repliers, 1) == 1)
        object_end(o);
}

static void release_badge_notice(struct notice *n)
{
    object_drop(&CONTAINER_OF(n, struct badge, notice)->object);
}

// The one end of a badge, by the last CALL or by destroy. The caller keeps a
// ref across it and holds no lock.
static void badge_end(struct badge *b)
{
    if (atomic_exchange(&b->revoked, true))
        return;
    struct endpoint *e = (struct endpoint *)object_pin(b->endpoint);
    if (e) {
        bool held = object_hold(&b->object);
        bool posted = false;
        {
            LOCKED(&e->lock);
            b->gone = true;
            if (held && !e->closed) {
                b->notice = (struct notice){
                    .tag = VX_TAG_BADGE_GONE, .cookie = b->cookie, .release = release_badge_notice};
                link_notice(e, &b->notice);
                posted = true;
            }
        }
        if (held && !posted)
            object_drop(&b->object);
        object_unpin(&e->object);
    }
    object_end(&b->object);
}

void badge_revoke(struct badge *b)
{
    // If the refs are gone, the last CALL went before them and ended it.
    if (!object_hold(&b->object))
        return;
    badge_end(b);
    object_drop(&b->object);
}

static void badge_entry(struct object *o, struct object *owner, uint16_t entry_kind,
                        uint32_t rights, int delta)
{
    (void)owner;
    (void)entry_kind;
    struct badge *b = (struct badge *)o;
    if (!(rights & VX_R_BADGE_CALL))
        return;
    if (delta > 0)
        atomic_fetch_add(&b->callers, 1);
    else if (atomic_fetch_sub(&b->callers, 1) == 1)
        badge_end(b);
}

uint32_t badge_new(struct account *payer, struct endpoint *e, uint64_t cookie, struct badge **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_BADGE, payer, &o);
    if (status != VX_OK)
        return status;
    struct badge *b = (struct badge *)o;
    b->endpoint = object_weak(&e->object);
    b->cookie = cookie;
    *out = b;
    return VX_OK;
}

static enum job_result destroy_badge(struct object *o)
{
    (void)o;
    return JOB_DESTROYED;
}

static void call_entry(struct object *o, struct object *owner, uint16_t entry_kind, uint32_t rights,
                       int delta)
{
    (void)owner;
    (void)rights;
    if (delta > 0)
        return; // a token is filled under the call lock
    struct ipc_call *c = (struct ipc_call *)o;
    if (entry_kind == VX_KIND_REPLY)
        token_closed(c);
    else
        discard(c);
}

static enum job_result destroy_call(struct object *o)
{
    source_end(o);
    return JOB_DESTROYED;
}

static struct lock *endpoint_lock(struct object *o)
{
    return &((struct endpoint *)o)->lock;
}

static struct watchers *endpoint_watchers(struct object *o)
{
    return &((struct endpoint *)o)->watchers;
}

// Bit 0: a call or notice is queued.
static uint64_t endpoint_level(struct object *o, uint64_t mask, uint64_t threshold)
{
    (void)threshold;
    return queued((struct endpoint *)o) ? mask & 1 : 0;
}

static struct lock *call_lock(struct object *o)
{
    return &((struct ipc_call *)o)->lock;
}

static struct watchers *call_watchers(struct object *o)
{
    return &((struct ipc_call *)o)->watchers;
}

// Bit 0: replied or ended, and not collected.
static uint64_t call_level(struct object *o, uint64_t mask, uint64_t threshold)
{
    (void)threshold;
    return ((struct ipc_call *)o)->s.state == CALL_DONE ? mask & 1 : 0;
}

void ipc_register(void)
{
    static const struct kind_ops endpoints = {.size = sizeof(struct endpoint),
                                              .queue = QUEUE_NOTIFY,
                                              .step = destroy_endpoint,
                                              .entry = endpoint_entry};
    static const struct kind_ops badges = {.size = sizeof(struct badge),
                                           .queue = QUEUE_NOTIFY,
                                           .step = destroy_badge,
                                           .entry = badge_entry};
    static const struct kind_ops calls = {.size = sizeof(struct ipc_call),
                                          .queue = QUEUE_NOTIFY,
                                          .step = destroy_call,
                                          .entry = call_entry};
    static const struct source_ops endpoint_source = {endpoint_lock, endpoint_watchers,
                                                      endpoint_level};
    static const struct source_ops call_source = {call_lock, call_watchers, call_level};
    object_register(VX_KIND_ENDPOINT, &endpoints);
    object_register(VX_KIND_BADGE, &badges);
    object_register(VX_KIND_PENDING, &calls);
    source_register(VX_KIND_ENDPOINT, &endpoint_source);
    source_register(VX_KIND_PENDING, &call_source);
    timer_set_call_expired(call_expired);
}
