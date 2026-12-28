// SPDX-License-Identifier: BSD-2-Clause
// Endpoints, badges, calls, notices, handle transfer, donation and handover
// through the system calls, against the host machine (M02-1 §7).
#include <kbase/donate.h>
#include <kbase/ipc.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <rt/test.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)
#define MS UINT64_C(1000000)
#define LOW 5
#define HIGH 6
#define BUFFERS 16

static struct domain *first;
static struct thread *boss; // runs whenever nothing above it can
static uint64_t own_domain, buffers;

// Where a test keeps each message: a page each.
#define OUT(i) (buffers + (i) * PAGE_SIZE) // call reply, or recv
#define IN(i) (OUT(i) + 1024)              // what is sent
#define EVENTS (OUT(0) + 2048)

static void settle(void)
{
    for (int i = 0; i < 100000 && object_work(8, 1); i++) {
    }
}

static struct thread *spawn(struct domain *d, unsigned priority)
{
    struct sched *s;
    struct thread *t;
    CHECK(sched_new(d->account, VX_SCHED_TIMESHARE, priority, 100000, 0, 0, &s) == VX_OK);
    CHECK(thread_new(d, s, USER_BASE, USER_BASE + MIB, 0, 0, &t) == VX_OK);
    object_drop(&s->object);
    return t;
}

// The current thread's call; a rewound one runs again until it blocks or ends.
static uint32_t again(void)
{
    struct thread *t = sched_current();
    for (int i = 0; i < 100000; i++) {
        uint64_t before = t->regs.r[12];
        syscall();
        if (atomic_load(&t->state) == THREAD_BLOCKED)
            return WAIT_BLOCKED;
        if (t->regs.r[12] == before)
            break;
    }
    return (uint32_t)t->regs.r[7];
}

static uint32_t sys(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                    uint64_t a4, uint64_t a5)
{
    struct thread *t = sched_current();
    uint64_t in[7] = {number, a0, a1, a2, a3, a4, a5};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    return again();
}

#define SYS6(op, a, b, c, d, e, f, ...) sys(VX_OP_##op, a, b, c, d, e, f)
#define CALL(op, ...) SYS6(op, __VA_ARGS__, 0, 0, 0, 0, 0, 0)
#define RESULT (sched_current()->regs.r[8])

static bool blocked(struct thread *t)
{
    return atomic_load(&t->state) == THREAD_BLOCKED;
}

static uint32_t status_of(struct thread *t)
{
    return (uint32_t)t->regs.r[7];
}

static void run(struct thread *t)
{
    for (int i = 0; i < 2000 && sched_current() != t; i++) {
        sched_give_way();
        sched_next();
    }
    CHECK(sched_current() == t);
}

static void boot(void)
{
    host_boot();
    account_reset();
    object_reset();
    space_reset();
    memory_register();
    domain_register();
    thread_register();
    waitset_reset();
    sync_register();
    sched_init(1);
    host_core = 0;
    host_now = MS;
    CHECK(domain_first(48 * MIB, &first) == VX_OK);
    boss = spawn(first, LOW);
    CHECK(sched_start(boss) && sched_next() == boss);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_MAP |
                             VX_R_DOMAIN_SPAWN,
                         &own_domain) == VX_OK);
    CHECK(CALL(mem_create, 0, 0, BUFFERS) == VX_OK);
    uint64_t memory = RESULT;
    CHECK(CALL(map, own_domain, memory, 0, BUFFERS * PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE) ==
          VX_OK);
    buffers = RESULT;
}

// A new thread, running: it makes the next call.
static struct thread *enter_at(struct domain *d, unsigned priority)
{
    struct thread *t = spawn(d, priority);
    CHECK(object_hold(&t->object)); // the test's second ref
    object_drop(&t->object);
    CHECK(sched_start(t));
    run(t);
    return t;
}

static struct thread *enter(struct domain *d)
{
    return enter_at(d, HIGH);
}

static void leave(struct thread *t)
{
    CHECK(blocked(t));
    CHECK(sched_next() != t);
}

// Runs t, which has been woken, and completes a rewound call.
static uint32_t resume(struct thread *t)
{
    run(t);
    if (t->op.waiting)
        return again();
    return status_of(t);
}

static void finish(struct thread *t)
{
    if (atomic_load(&t->state) != THREAD_EXITED) {
        bool current = sched_current() == t;
        thread_kill(t);
        if (current || sched_current() == t)
            sched_next();
    }
    CHECK(atomic_load(&t->state) == THREAD_EXITED);
    object_drop(&t->object);
}

static struct object *object_of(uint64_t handle)
{
    PINNED p = {0};
    CHECK(handle_get(&first->handles, handle, UINT32_MAX, &p) == VX_OK);
    return p.object;
}

static struct endpoint *endpoint_of(uint64_t handle)
{
    return (struct endpoint *)object_of(handle);
}

static uint64_t weaker(uint64_t handle, uint64_t rights)
{
    CHECK(CALL(copy, handle, rights) == VX_OK);
    return RESULT;
}

static uint64_t new_endpoint(void)
{
    CHECK(CALL(endpoint_create, 0) == VX_OK);
    return RESULT;
}

static uint64_t new_signal(void)
{
    CHECK(CALL(signal_create, 0) == VX_OK);
    return RESULT;
}

static uint64_t new_badge(uint64_t endpoint, uint64_t cookie)
{
    CHECK(CALL(badge_create, endpoint, cookie) == VX_OK);
    return RESULT;
}

static struct vx_msg message(uint64_t tag, unsigned words, unsigned handles, uint64_t w0,
                             uint64_t w1, uint64_t w2)
{
    return (struct vx_msg){.tag = tag, .words = words, .handles = handles, .word = {w0, w1, w2}};
}

static void put(uint64_t va, const struct vx_msg *m)
{
    CHECK(space_copy_out(&first->space, va, m, sizeof *m) == VX_OK);
}

static struct vx_msg msg_at(uint64_t va)
{
    struct vx_msg m;
    CHECK(space_copy_in(&first->space, &m, va, sizeof m) == VX_OK);
    return m;
}

static struct vx_received received(uint64_t va)
{
    struct vx_received r;
    CHECK(space_copy_in(&first->space, &r, va, sizeof r) == VX_OK);
    return r;
}

// A one-word message ready at IN(i).
static uint64_t word_msg(unsigned i, uint64_t word)
{
    struct vx_msg m = message(7, 1, 0, word, 0, 0);
    put(IN(i), &m);
    return IN(i);
}

static uint64_t handle_msg(unsigned i, uint64_t h)
{
    struct vx_msg m = message(7, 1, 1, h, 0, 0);
    put(IN(i), &m);
    return IN(i);
}

// A client that has sent `word` to `to` and waits for the reply at OUT(i).
static struct thread *client_at(uint64_t to, unsigned i, uint64_t word, unsigned priority,
                                uint64_t deadline)
{
    struct thread *t = enter_at(first, priority);
    CHECK(CALL(call, to, word_msg(i, word), OUT(i), deadline) == WAIT_BLOCKED);
    leave(t);
    return t;
}

static struct thread *client(uint64_t to, unsigned i, uint64_t word)
{
    return client_at(to, i, word, HIGH, 0);
}

static uint64_t heap_free(void)
{
    return account_limit(first->account) - account_used(first->account);
}

// Takes what is left of the budget.
static uint64_t drain(void)
{
    uint64_t left = heap_free();
    CHECK(account_charge(first->account, left) == VX_OK);
    return left;
}

static uint32_t slots[VX_HANDLES_MAX];
static unsigned taken;

static void fill_table(unsigned leave_free)
{
    taken = 0;
    while (handle_reserve(&first->handles, 1, &slots[taken]) == VX_OK)
        taken++;
    handle_unreserve(&first->handles, leave_free, slots + taken - leave_free);
    taken -= leave_free;
}

static void free_table(void)
{
    handle_unreserve(&first->handles, taken, slots);
    taken = 0;
}

// ---- a call and its reply ----

static void test_round_trip(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct thread *server = enter(first);
    CHECK(CALL(recv, e, OUT(1)) == WAIT_BLOCKED);
    leave(server);
    struct thread *a = client_at(e, 2, 41, HIGH, host_now + 100 * MS);
    CHECK(!blocked(server));
    CHECK(resume(server) == VX_OK);
    struct vx_received r = received(OUT(1));
    CHECK(!r.flags && !r.cookie && r.token && r.msg.tag == 7 && r.msg.words == 1 &&
          r.msg.word[0] == 41);
    // The token has no rights: held answers NO_RIGHTS, consumed BAD_HANDLE.
    CHECK(CALL(info, r.token) == VX_NO_RIGHTS);
    CHECK(CALL(copy, r.token, 0) == VX_NO_RIGHTS);
    CHECK(CALL(attenuate, r.token, 0) == VX_OK);
    CHECK(blocked(a) && a->op.call && a->op.call->timer.in_heap);
    struct ipc_call *c = a->op.call;
    CHECK(CALL(reply, r.token, word_msg(1, 42)) == VX_OK);
    // A finished call holds no timer.
    CHECK(!c->timer.in_heap);
    CHECK(CALL(info, r.token) == VX_BAD_HANDLE);
    CHECK(CALL(reply, r.token, word_msg(1, 43)) == VX_BAD_HANDLE);
    CHECK(!blocked(a) && resume(a) == VX_OK && !a->op.number && !a->op.call);
    struct vx_msg m = msg_at(OUT(2));
    CHECK(m.tag == 7 && m.words == 1 && m.word[0] == 42);
    finish(a);
    finish(server);
    settle();
}

// reply_recv: replies once, then receives the next.
static void test_reply_recv(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct thread *a = client(e, 2, 1);
    struct thread *server = enter(first);
    CHECK(CALL(recv, e, OUT(1)) == VX_OK);
    uint64_t token = received(OUT(1)).token;
    CHECK(CALL(reply_recv, token, IN(1) + 4, e, OUT(1)) == VX_INVALID);
    // A receive that would fail is found first: nothing is replied.
    CHECK(CALL(reply_recv, token, word_msg(1, 2), e, OUT(1) + 4) == VX_INVALID);
    CHECK(CALL(info, token) == VX_NO_RIGHTS && blocked(a));
    CHECK(CALL(reply_recv, token, word_msg(1, 2), e, OUT(1)) == WAIT_BLOCKED);
    leave(server);
    CHECK(!blocked(a) && resume(a) == VX_OK && msg_at(OUT(2)).word[0] == 2);
    finish(a);
    struct thread *b = client(e, 3, 3);
    CHECK(resume(server) == VX_OK && received(OUT(1)).msg.word[0] == 3 && !server->op.number);
    token = received(OUT(1)).token;
    // The receive half times out: the reply stands.
    CHECK(CALL(reply_recv, token, word_msg(1, 4), e, OUT(1), host_now + MS) == WAIT_BLOCKED);
    leave(server);
    host_now += MS;
    sched_timer();
    CHECK(resume(server) == VX_TIMED_OUT && !server->op.number);
    CHECK(CALL(info, token) == VX_BAD_HANDLE);
    CHECK(resume(b) == VX_OK && msg_at(OUT(3)).word[0] == 4);
    finish(b);
    finish(server);
}

// ---- every status ----

static void test_create_statuses(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal();
    CHECK(CALL(badge_create, 999, 1) == VX_BAD_HANDLE);
    CHECK(CALL(badge_create, s, 1) == VX_BAD_HANDLE);
    CHECK(CALL(badge_create, weaker(e, VX_R_ENDPOINT_CALL), 1) == VX_NO_RIGHTS);
    uint64_t b = new_badge(e, 1);
    CHECK(CALL(badge_create, b, 1) == VX_BAD_HANDLE);
    fill_table(0);
    CHECK(CALL(endpoint_create, 0) == VX_LIMIT);
    CHECK(CALL(badge_create, e, 1) == VX_LIMIT);
    free_table();
    uint64_t left = drain();
    CHECK(CALL(endpoint_create, 0) == VX_BUDGET);
    CHECK(CALL(badge_create, e, 1) == VX_BUDGET);
    account_uncharge(first->account, left);

    CHECK(CALL(destroy, 999) == VX_BAD_HANDLE);
    CHECK(CALL(destroy, e) == VX_NO_RIGHTS);
    CHECK(CALL(destroy, weaker(b, VX_R_BADGE_CALL)) == VX_NO_RIGHTS);
    CHECK(CALL(destroy, b) == VX_OK);
    CHECK(CALL(destroy, b) == VX_REVOKED);
    object_end(object_of(e));
    CHECK(CALL(badge_create, e, 1) == VX_REVOKED);
    settle();

    boot();
    while (frame_alloc(0)) {
    }
    CHECK(CALL(endpoint_create, 0) == VX_NO_MEMORY);
}

// The checks call and call_start share.
static void send_statuses(unsigned op)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal(), ended = new_signal();
    bool start = op == VX_OP_call_start;
    uint64_t out = start ? 0 : OUT(2), ok = word_msg(2, 1);
#define SEND(to, msg, o, deadline)                                                                 \
    (start ? sys(op, to, msg, deadline, 0, 0, 0) : sys(op, to, msg, o, deadline, 0, 0))
    CHECK(SEND(999, ok, out, 0) == VX_BAD_HANDLE);
    CHECK(SEND(s, ok, out, 0) == VX_BAD_HANDLE);
    CHECK(SEND(weaker(e, VX_R_ENDPOINT_REPLY), ok, out, 0) == VX_NO_RIGHTS);
    CHECK(SEND(weaker(new_badge(e, 1), VX_R_DESTROY), ok, out, 0) == VX_NO_RIGHTS);
    CHECK(SEND(e, IN(2) + 4, out, 0) == VX_INVALID);
    CHECK(SEND(e, 0x1000, out, 0) == VX_INVALID);
    struct vx_msg m = message(0, 33, 0, 0, 0, 0);
    put(IN(3), &m);
    CHECK(SEND(e, IN(3), out, 0) == VX_INVALID);
    m = message(0, 8, 4, 0, 0, 0);
    put(IN(3), &m);
    CHECK(SEND(e, IN(3), out, 0) == VX_INVALID);
    m = message(0, 1, 2, 0, 0, 0);
    put(IN(3), &m);
    CHECK(SEND(e, IN(3), out, 0) == VX_INVALID);
    // A handle that fails takes back the one staged before it.
    uint64_t kept = weaker(e, VX_R_GRANT | VX_R_ENDPOINT_REPLY);
    uint32_t repliers = endpoint_of(e)->repliers;
    m = message(0, 2, 2, kept, 0, 0);
    put(IN(3), &m);
    CHECK(SEND(e, IN(3), out, 0) == VX_BAD_HANDLE);
    m = message(0, 2, 2, kept, weaker(s, VX_R_SIGNAL_RAISE), 0);
    put(IN(3), &m);
    CHECK(SEND(e, IN(3), out, 0) == VX_NO_RIGHTS);
    object_end(object_of(ended));
    m = message(0, 2, 2, kept, ended, 0);
    put(IN(3), &m);
    CHECK(SEND(e, IN(3), out, 0) == VX_REVOKED);
    CHECK(endpoint_of(e)->repliers == repliers);
    CHECK(SEND(e, ok, out, 1) == VX_INVALID);
    if (!start) {
        CHECK(SEND(e, ok, OUT(2) + 4, 0) == VX_INVALID);
        CHECK(SEND(e, ok, 0x1000, 0) == VX_INVALID);
        CHECK(SEND(e, ok, out, MS / 2) == VX_TIMED_OUT);
        thread_cancel(sched_current(), false);
        CHECK(SEND(e, ok, out, 0) == VX_CANCELED);
        CHECK(!atomic_load(&sched_current()->cancel));
    }
    CHECK(list_empty(&endpoint_of(e)->calls));
    struct badge *b = nullptr;
    uint64_t revoked = new_badge(e, 2);
    b = (struct badge *)object_of(revoked);
    badge_revoke(b);
    CHECK(SEND(revoked, ok, out, 0) == VX_REVOKED);
    settle();

    uint64_t left = drain();
    CHECK(SEND(e, ok, out, 0) == VX_BUDGET);
    account_uncharge(first->account, left);
    if (start) {
        fill_table(0);
        CHECK(SEND(e, ok, out, 0) == VX_LIMIT);
        free_table();
        object_end(object_of(e));
        CHECK(SEND(e, ok, out, 0) == VX_REVOKED);
    }
#undef SEND
    settle();
}

static void test_no_frames(void)
{
    boot();
    uint64_t e = new_endpoint();
    uint64_t msg = word_msg(2, 1);
    while (frame_alloc(0)) {
    }
    CHECK(CALL(call_start, e, msg) == VX_NO_MEMORY);
    CHECK(CALL(call, e, msg, OUT(2)) == VX_NO_MEMORY);
}

static uint64_t start(uint64_t to, uint64_t word, uint64_t deadline)
{
    CHECK(CALL(call_start, to, word_msg(3, word), deadline) == VX_OK);
    return RESULT;
}

static uint64_t take(uint64_t e, unsigned i)
{
    CHECK(CALL(recv, e, OUT(i), 1) == VX_OK);
    return received(OUT(i)).token;
}

static void test_pending(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal();
    CHECK(CALL(call_result, 999, OUT(4)) == VX_BAD_HANDLE);
    CHECK(CALL(call_result, s, OUT(4)) == VX_BAD_HANDLE);
    CHECK(CALL(call_cancel, s) == VX_BAD_HANDLE);
    uint64_t p = start(e, 1, 0);
    CHECK(CALL(info, p) == VX_OK && RESULT == VX_KIND_PENDING);
    CHECK(CALL(copy, p, 0) == VX_NO_RIGHTS);
    CHECK(CALL(call_result, p, OUT(4) + 4) == VX_INVALID);
    CHECK(CALL(call_result, p, OUT(4)) == VX_WOULD_BLOCK);
    uint64_t token = take(e, 1);
    CHECK(CALL(call_result, p, OUT(4)) == VX_WOULD_BLOCK);
    CHECK(CALL(reply, token, word_msg(1, 9)) == VX_OK);
    CHECK(CALL(call_result, p, OUT(4)) == VX_OK && msg_at(OUT(4)).word[0] == 9);
    CHECK(CALL(call_result, p, OUT(4)) == VX_REVOKED);
    CHECK(CALL(call_cancel, p) == VX_REVOKED);
    CHECK(CALL(close, p) == VX_OK);

    // Canceled while queued: it never arrives.
    p = start(e, 2, 0);
    CHECK(CALL(call_cancel, p) == VX_OK && CALL(call_cancel, p) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    CHECK(CALL(call_result, p, OUT(4)) == VX_CANCELED);
    // Canceled while taken: the server hears, and its reply is refused.
    p = start(e, 3, 0);
    token = take(e, 1);
    CHECK(CALL(call_cancel, p) == VX_OK);
    CHECK(CALL(recv, e, OUT(5), 1) == VX_OK);
    struct vx_received r = received(OUT(5));
    CHECK(r.flags == VX_RECEIVED_KERNEL && !r.token && r.msg.tag == VX_TAG_CALL_GONE &&
          r.msg.words == 1 && r.msg.word[0] == token);
    CHECK(CALL(reply, token, word_msg(1, 9)) == VX_REVOKED);
    CHECK(CALL(info, token) == VX_BAD_HANDLE);
    CHECK(CALL(call_result, p, OUT(4)) == VX_CANCELED);

    // Ended by its deadline, queued and taken.
    p = start(e, 4, host_now + MS);
    host_now += MS;
    sched_timer();
    CHECK(CALL(call_result, p, OUT(4)) == VX_TIMED_OUT);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    p = start(e, 5, host_now + MS);
    token = take(e, 1);
    host_now += MS; // passed, and nothing has popped it
    CHECK(CALL(reply, token, word_msg(1, 9)) == VX_REVOKED);
    CHECK(CALL(call_result, p, OUT(4)) == VX_TIMED_OUT);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK); // no notice is owed
    p = start(e, 6, host_now + MS);
    token = take(e, 1);
    host_now += MS;
    CHECK(CALL(call_result, p, OUT(4)) == VX_TIMED_OUT);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).msg.tag == VX_TAG_CALL_GONE);
    CHECK(CALL(close, token) == VX_OK);

    // The token closed unanswered.
    p = start(e, 7, 0);
    token = take(e, 1);
    CHECK(CALL(close, token) == VX_OK);
    CHECK(CALL(call_result, p, OUT(4)) == VX_CANCELED);
    // A token whose call has been collected is consumed by the reply.
    p = start(e, 8, 0);
    token = take(e, 1);
    CHECK(CALL(call_cancel, p) == VX_OK);
    CHECK(CALL(call_result, p, OUT(4)) == VX_CANCELED);
    CHECK(CALL(reply, token, word_msg(1, 9)) == VX_REVOKED);
    CHECK(CALL(info, token) == VX_BAD_HANDLE);

    // The PendingCall closed: queued is withdrawn, taken is told.
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK); // that one's notice
    p = start(e, 9, 0);
    CHECK(CALL(close, p) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    p = start(e, 10, 0);
    token = take(e, 1);
    CHECK(CALL(close, p) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).msg.word[0] == token);
    CHECK(CALL(close, token) == VX_OK);
    p = start(e, 11, 0);
    object_end(object_of(p));
    CHECK(CALL(call_result, p, OUT(4)) == VX_REVOKED);
    CHECK(CALL(close, p) == VX_OK);
    settle();
}

static void test_recv_statuses(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal();
    CHECK(CALL(recv, 999, OUT(1)) == VX_BAD_HANDLE);
    CHECK(CALL(recv, s, OUT(1)) == VX_BAD_HANDLE);
    CHECK(CALL(recv, weaker(e, VX_R_ENDPOINT_CALL), OUT(1)) == VX_NO_RIGHTS);
    CHECK(CALL(recv, e, OUT(1) + 4) == VX_INVALID);
    CHECK(CALL(recv, e, 0x1000) == VX_INVALID);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    CHECK(CALL(recv, e, OUT(1), MS / 2) == VX_TIMED_OUT);
    struct thread *t = enter(first);
    thread_cancel(t, false);
    CHECK(CALL(recv, e, OUT(1)) == VX_CANCELED);
    CHECK(CALL(recv, e, OUT(1), host_now + MS) == WAIT_BLOCKED);
    leave(t);
    host_now += MS;
    sched_timer();
    CHECK(resume(t) == VX_TIMED_OUT);
    CHECK(CALL(recv, e, OUT(1)) == WAIT_BLOCKED);
    leave(t);
    thread_cancel(t, false);
    CHECK(resume(t) == VX_CANCELED && !atomic_load(&t->cancel));
    finish(t);

    // No slot for the token: the call stays.
    uint64_t p = start(e, 1, 0);
    fill_table(0);
    CHECK(CALL(recv, e, OUT(1)) == VX_LIMIT);
    free_table();
    CHECK(take(e, 1));
    CHECK(CALL(call_result, p, OUT(4)) == VX_WOULD_BLOCK);
    object_end(object_of(e));
    CHECK(CALL(recv, e, OUT(1)) == VX_REVOKED);
    settle();
}

static void test_reply_statuses(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal();
    uint64_t p = start(e, 1, 0), token = take(e, 1);
    CHECK(CALL(reply, 999, IN(1)) == VX_BAD_HANDLE);
    CHECK(CALL(reply, s, IN(1)) == VX_BAD_HANDLE);
    CHECK(CALL(reply_recv, s, IN(1), e, OUT(1)) == VX_BAD_HANDLE);
    CHECK(CALL(reply_recv, token, IN(1), s, OUT(1)) == VX_BAD_HANDLE);
    CHECK(CALL(reply_recv, token, IN(1), weaker(e, VX_R_ENDPOINT_CALL), OUT(1)) == VX_NO_RIGHTS);
    // A bad message leaves the token.
    CHECK(CALL(reply, token, IN(1) + 4) == VX_INVALID);
    CHECK(CALL(reply, token, handle_msg(1, 999)) == VX_BAD_HANDLE);
    CHECK(CALL(reply, token, handle_msg(1, weaker(s, 0))) == VX_NO_RIGHTS);
    uint64_t ended = new_signal();
    object_end(object_of(ended));
    CHECK(CALL(reply, token, handle_msg(1, ended)) == VX_REVOKED);
    CHECK(CALL(info, token) == VX_NO_RIGHTS);
    CHECK(CALL(reply, token, word_msg(1, 2)) == VX_OK);
    CHECK(CALL(call_result, p, OUT(4)) == VX_OK);
    settle();
}

// ---- handles in messages ----

static void test_transfer(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal(), other = new_endpoint();
    struct endpoint *o = endpoint_of(other);
    uint64_t sent = weaker(other, VX_R_GRANT | VX_R_ENDPOINT_REPLY);
    CHECK(o->repliers == 2);

    // Sent and received: a new handle with the sender's rights.
    CHECK(CALL(call_start, e, handle_msg(3, sent)) == VX_OK);
    uint64_t p = RESULT;
    CHECK(o->repliers == 3); // staged counts
    uint64_t token = take(e, 1);
    struct vx_received r = received(OUT(1));
    uint64_t got = r.msg.word[0];
    CHECK(r.msg.handles == 1 && !(r.flags & VX_RECEIVED_HANDLES_LOST) && got && got != sent);
    CHECK(o->repliers == 3);
    CHECK(CALL(info, got) == VX_NO_RIGHTS && CALL(recv, got, OUT(5), 1) == VX_WOULD_BLOCK);
    CHECK(CALL(close, got) == VX_OK && o->repliers == 2);

    // A reply's handles, installed when collected.
    settle();
    boot();
    e = new_endpoint();
    s = new_signal();
    p = start(e, 1, 0);
    token = take(e, 1);
    uint64_t grant = weaker(s, VX_R_GRANT | VX_R_SIGNAL_RAISE);
    CHECK(CALL(reply, token, handle_msg(1, grant)) == VX_OK);
    CHECK(CALL(call_result, p, OUT(4)) == VX_OK);
    got = msg_at(OUT(4)).word[0];
    CHECK(got && got != grant && CALL(signal_raise, got, 1) == VX_OK);

    // No slot for them: the status, and they are closed.
    other = new_endpoint();
    o = endpoint_of(other);
    sent = weaker(other, VX_R_GRANT | VX_R_ENDPOINT_REPLY);
    p = start(e, 1, 0);
    token = take(e, 1);
    CHECK(CALL(reply, token, handle_msg(1, sent)) == VX_OK);
    CHECK(o->repliers == 3);
    fill_table(0);
    CHECK(CALL(call_result, p, OUT(4)) == VX_LIMIT);
    free_table();
    CHECK(o->repliers == 2);
    CHECK(CALL(call_result, p, OUT(4)) == VX_REVOKED);

    // A receiver with room for the token only: delivered, handles lost.
    CHECK(CALL(call_start, e, handle_msg(3, sent)) == VX_OK);
    p = RESULT;
    fill_table(1);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK);
    free_table();
    r = received(OUT(1));
    CHECK(r.flags == VX_RECEIVED_HANDLES_LOST && r.token && r.msg.handles == 1 && !r.msg.word[0]);
    CHECK(o->repliers == 2);
    CHECK(CALL(close, r.token) == VX_OK);

    // Withdrawn before it was taken, or replied and never collected.
    CHECK(CALL(call_start, e, handle_msg(3, sent)) == VX_OK);
    p = RESULT;
    CHECK(o->repliers == 3 && CALL(call_cancel, p) == VX_OK && o->repliers == 2);
    p = start(e, 1, 0);
    token = take(e, 1);
    CHECK(CALL(reply, token, handle_msg(1, sent)) == VX_OK && o->repliers == 3);
    CHECK(CALL(close, p) == VX_OK && o->repliers == 2);
    // A reply nobody waits for.
    p = start(e, 1, 0);
    token = take(e, 1);
    CHECK(CALL(call_cancel, p) == VX_OK);
    CHECK(CALL(reply, token, handle_msg(1, sent)) == VX_REVOKED && o->repliers == 2);

    // Staged handles with REPLY keep their endpoint until they are disposed of.
    CHECK(CALL(call_start, e, handle_msg(3, sent)) == VX_OK);
    p = RESULT;
    CHECK(CALL(close, sent) == VX_OK && CALL(close, other) == VX_OK);
    CHECK(o->repliers == 1 && !life_dead(&o->object.life));
    CHECK(CALL(close, p) == VX_OK);
    CHECK(life_dead(&o->object.life));
    settle();
}

// A sync caller with no slot for the reply's handles; an unwritable reply.
static void test_transfer_sync(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal();
    uint64_t grant = weaker(s, VX_R_GRANT | VX_R_SIGNAL_RAISE);
    struct thread *a = client(e, 2, 1);
    uint64_t token = take(e, 1);
    CHECK(CALL(reply, token, handle_msg(1, grant)) == VX_OK);
    fill_table(0);
    CHECK(resume(a) == VX_LIMIT);
    free_table();
    finish(a);

    // Killed with the reply waiting: its handles go.
    uint64_t other = new_endpoint(), sent = weaker(other, VX_R_GRANT | VX_R_ENDPOINT_REPLY);
    a = client(e, 2, 1);
    token = take(e, 1);
    CHECK(CALL(reply, token, handle_msg(1, sent)) == VX_OK);
    CHECK(endpoint_of(other)->repliers == 3);
    finish(a);
    CHECK(endpoint_of(other)->repliers == 2);
    settle();
}

// MANAGE of a domain travels only from an ancestor.
static void test_transfer_domain(void)
{
    boot();
    uint64_t e = new_endpoint();
    CHECK(CALL(domain_create, 0, HIGH, 256) == VX_OK);
    uint64_t child = RESULT;
    struct domain *d = (struct domain *)object_of(child);
    CHECK(object_hold(&d->object));
    CHECK(d->managers == 1);
    CHECK(CALL(call_start, e, handle_msg(3, child)) == VX_OK);
    uint64_t p = RESULT;
    CHECK(d->managers == 2);
    CHECK(CALL(close, child) == VX_OK);
    CHECK(d->managers == 1 && !domain_is_dead(d));
    CHECK(CALL(close, p) == VX_OK); // the last MANAGE goes with the message
    settle();
    CHECK(d->managers == 0 && domain_is_dead(d));
    object_drop(&d->object);
    settle();
}

// ---- badges and notices ----

static void test_badge(void)
{
    boot();
    uint64_t e = new_endpoint();
    uint64_t b = new_badge(e, 77);
    CHECK(CALL(call_start, b, word_msg(3, 1)) == VX_OK);
    uint64_t p = RESULT;
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK);
    struct vx_received r = received(OUT(1));
    CHECK(r.flags == VX_RECEIVED_BADGE && r.cookie == 77);
    CHECK(CALL(close, r.token) == VX_OK && CALL(close, p) == VX_OK);

    // destroy: the notice, then nothing more through it.
    uint64_t queued = start(b, 1, 0);
    CHECK(CALL(destroy, b) == VX_OK);
    CHECK(CALL(call_start, b, word_msg(3, 2)) == VX_REVOKED);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK);
    r = received(OUT(1));
    CHECK(r.flags == VX_RECEIVED_KERNEL && r.cookie == 77 && r.msg.tag == VX_TAG_BADGE_GONE &&
          !r.msg.words && !r.token);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    CHECK(CALL(call_result, queued, OUT(4)) == VX_REVOKED);
    CHECK(CALL(destroy, b) == VX_REVOKED);

    // The last CALL goes, a DESTROY-only handle left.
    b = new_badge(e, 78);
    uint64_t minter = weaker(b, VX_R_DESTROY);
    uint64_t grantee = weaker(b, VX_R_BADGE_CALL);
    CHECK(CALL(close, b) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    CHECK(CALL(close, grantee) == VX_OK);
    CHECK(CALL(destroy, minter) == VX_REVOKED);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).cookie == 78);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK); // once

    // A sync caller queued through a badge that goes is told.
    b = new_badge(e, 79);
    struct thread *a = client(b, 2, 1);
    CHECK(CALL(destroy, b) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).cookie == 79);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    CHECK(!blocked(a) && resume(a) == VX_REVOKED);
    finish(a);
    settle();
}

// Notices need no slot, charge or memory, and many queue at once.
static void test_notices_short(void)
{
    boot();
    uint64_t e = new_endpoint();
    static uint64_t badge[40];
    for (int i = 0; i < 40; i++)
        badge[i] = new_badge(e, 100 + i);
    uint64_t p = start(e, 1, 0), token = take(e, 1);
    struct thread *server = enter(first);
    CHECK(CALL(recv, e, OUT(1)) == WAIT_BLOCKED);
    leave(server);
    for (int i = 0; i < 40; i++)
        CHECK(CALL(close, badge[i]) == VX_OK);
    fill_table(0);
    uint64_t left = drain();
    while (frame_alloc(0)) {
    }
    CHECK(CALL(call_cancel, p) == VX_OK);
    CHECK(resume(server) == VX_OK && received(OUT(1)).cookie == 100);
    for (int i = 1; i < 40; i++)
        CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).cookie == 100u + i);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).msg.word[0] == token);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_WOULD_BLOCK);
    account_uncharge(first->account, left);
    free_table();
    finish(server);
    settle();
}

// ---- many receivers and many calls ----

static void test_duty(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct thread *one = enter(first);
    CHECK(CALL(recv, e, OUT(1)) == WAIT_BLOCKED);
    leave(one);
    struct thread *two = enter(first);
    CHECK(CALL(recv, e, OUT(2)) == WAIT_BLOCKED);
    leave(two);
    uint64_t p = start(e, 5, 0);
    CHECK(!blocked(one) && blocked(two));
    finish(one); // woken, and never runs
    CHECK(!blocked(two) && resume(two) == VX_OK && received(OUT(2)).msg.word[0] == 5);
    CHECK(CALL(close, p) == VX_OK);
    CHECK(CALL(recv, e, OUT(2), 1) == VX_OK); // call gone
    finish(two);

    // Woken, and its output gone: another is woken.
    one = enter(first);
    CHECK(CALL(mem_create, 0, 0, 1) == VX_OK);
    uint64_t memory = RESULT;
    CHECK(CALL(map, own_domain, memory, 0, PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE) == VX_OK);
    uint64_t va = RESULT;
    CHECK(CALL(recv, e, va) == WAIT_BLOCKED);
    leave(one);
    two = enter(first);
    CHECK(CALL(recv, e, OUT(2)) == WAIT_BLOCKED);
    leave(two);
    uint64_t at = va;
    uint64_t pages = 1;
    CHECK(space_unmap(&first->space, &at, &pages) == VX_OK);
    p = start(e, 6, 0);
    CHECK(resume(one) == VX_INVALID);
    CHECK(!blocked(two) && resume(two) == VX_OK && received(OUT(2)).msg.word[0] == 6);
    finish(one);
    finish(two);
    settle();
}

static void test_priority_order(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct thread *a = client_at(e, 2, 1, HIGH, 0);
    struct thread *b = client_at(e, 3, 2, HIGH + 2, 0);
    struct thread *c = client_at(e, 4, 3, HIGH + 2, 0);
    static const uint64_t order[] = {2, 3, 1};
    for (int i = 0; i < 3; i++) {
        CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).msg.word[0] == order[i]);
        CHECK(CALL(reply, received(OUT(1)).token, word_msg(1, 0)) == VX_OK);
    }
    finish(a);
    finish(b);
    finish(c);
}

// Calls that may not be delivered are ended in passes.
static void test_many_gone(void)
{
    boot();
    uint64_t e = new_endpoint(), b = new_badge(e, 1);
    static uint64_t p[30];
    for (int i = 0; i < 30; i++)
        p[i] = start(b, i, 0);
    uint64_t live = start(e, 99, 0);
    CHECK(CALL(destroy, b) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK); // badge gone
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).msg.word[0] == 99);
    for (int i = 0; i < 30; i++)
        CHECK(CALL(call_result, p[i], OUT(4)) == VX_REVOKED);
    CHECK(CALL(close, live) == VX_OK);
    settle();
}

// ---- the endpoint ends ----

static void test_endpoint_end(void)
{
    boot();
    uint64_t e = new_endpoint();
    uint64_t caller = weaker(e, VX_R_ENDPOINT_CALL);
    static uint64_t p[70];
    for (int i = 0; i < 70; i++)
        p[i] = start(caller, i, i & 1 ? host_now + 1000 * MS : 0);
    uint64_t token = take(e, 1);
    uint64_t late = start(caller, 70, 0);
    struct thread *a = client(caller, 2, 1);
    uint64_t b = new_badge(e, 1);
    CHECK(CALL(close, new_badge(e, 2)) == VX_OK); // a notice left undelivered
    struct endpoint *object = endpoint_of(e);
    CHECK(CALL(close, e) == VX_OK);
    settle();
    CHECK(object->closed && list_empty(&object->calls) && list_empty(&object->notices));
    CHECK(!blocked(a) && resume(a) == VX_REVOKED);
    for (int i = 1; i < 70; i++)
        CHECK(CALL(call_result, p[i], OUT(4)) == VX_REVOKED);
    CHECK(CALL(call_result, late, OUT(4)) == VX_REVOKED);
    CHECK(CALL(call_start, caller, word_msg(3, 1)) == VX_REVOKED);
    CHECK(CALL(call_start, b, word_msg(3, 1)) == VX_REVOKED);
    CHECK(CALL(destroy, b) == VX_OK);
    // A call taken before stays the token holder's to answer.
    CHECK(CALL(call_result, p[0], OUT(4)) == VX_WOULD_BLOCK);
    CHECK(CALL(reply, token, word_msg(1, 3)) == VX_OK);
    CHECK(CALL(call_result, p[0], OUT(4)) == VX_OK);
    finish(a);

    // Receivers hear, more than one step of them.
    e = new_endpoint();
    static struct thread *t[40];
    for (int i = 0; i < 40; i++) {
        t[i] = enter(first);
        CHECK(CALL(recv, e, OUT(2)) == WAIT_BLOCKED);
        leave(t[i]);
    }
    CHECK(CALL(close, e) == VX_OK);
    settle();
    for (int i = 0; i < 40; i++) {
        CHECK(!blocked(t[i]) && resume(t[i]) == VX_REVOKED);
        finish(t[i]);
    }
}

// ---- a domain's death ----

static void test_reap(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct domain *d;
    CHECK(domain_new(first, 0, HIGH, 8 * MIB, &d) == VX_OK);
    uint64_t theirs;
    CHECK(object_hold(object_of(e)));
    CHECK(handle_install(&d->handles, object_of(e), VX_R_ENDPOINT_REPLY, &theirs) == VX_OK);
    struct memory *m;
    uint64_t va;
    CHECK(memory_new(d->account, 2, 0, 0, &m) == VX_OK);
    CHECK(space_map(&d->space, m, 0, 2, 0, 3, 3, &va) == VX_OK);
    object_drop(&m->object);

    struct thread *a = client(e, 2, 1); // will be taken by the doomed server
    uint64_t p = start(e, 2, 0);
    struct thread *server = enter(d);
    CHECK(CALL(recv, theirs, va, 1) == VX_OK);
    CHECK(CALL(recv, theirs, va + PAGE_SIZE, 1) == VX_OK);
    CHECK(CALL(recv, theirs, va) == WAIT_BLOCKED);
    leave(server);
    domain_kill(d, VX_CAUSE_KILLED, 0);
    settle();
    CHECK(domain_is_dead(d));
    CHECK(!blocked(a) && resume(a) == VX_CANCELED);
    CHECK(CALL(call_result, p, OUT(4)) == VX_CANCELED);
    finish(a);
    object_drop(&server->object);
    object_drop(&d->object);
    settle();
}

static void test_balance(void)
{
    boot();
    uint64_t before = account_used(first->account);
    struct domain *d;
    CHECK(domain_new(first, 0, HIGH, 8 * MIB, &d) == VX_OK);
    struct thread *t = enter(d);
    CHECK(CALL(endpoint_create, 0) == VX_OK);
    uint64_t e = RESULT;
    CHECK(CALL(badge_create, e, 1) == VX_OK);
    struct memory *m;
    uint64_t va;
    CHECK(memory_new(d->account, 1, 0, 0, &m) == VX_OK);
    CHECK(space_map(&d->space, m, 0, 1, 0, 3, 3, &va) == VX_OK);
    object_drop(&m->object);
    CHECK(CALL(call_start, e, va, host_now + 1000 * MS) == VX_OK);
    CHECK(CALL(call_start, e, va) == VX_OK);
    CHECK(CALL(recv, e, va + 512, 1) == VX_OK);
    CHECK(CALL(call, e, va, va + 1024, host_now + 1000 * MS) == WAIT_BLOCKED);
    leave(t);
    domain_kill(d, VX_CAUSE_KILLED, 0);
    settle();
    sched_next();
    settle();
    CHECK(domain_is_dead(d));
    object_drop(&t->object);
    object_drop(&d->object);
    settle();
    CHECK(account_used(first->account) == before);
}

// ---- Wait_Set ----

static void test_sources(void)
{
    boot();
    uint64_t e = new_endpoint();
    CHECK(CALL(waitset_create, 0) == VX_OK);
    uint64_t set = RESULT;
    CHECK(CALL(waitset_watch, set, weaker(e, VX_R_ENDPOINT_CALL), 1, 1) == VX_NO_RIGHTS);
    CHECK(CALL(waitset_watch, set, e, 1, 10) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    uint64_t p = start(e, 1, 0);
    CHECK(CALL(waitset_watch, set, p, 1, 11) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_OK && RESULT == 1);
    uint64_t token = take(e, 1);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(reply, token, word_msg(1, 1)) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_OK && RESULT == 1);
    struct vx_event event;
    CHECK(space_copy_in(&first->space, &event, EVENTS, sizeof event) == VX_OK);
    CHECK(event.cookie == 11 && event.kind == VX_KIND_PENDING);
    CHECK(CALL(call_result, p, OUT(4)) == VX_OK);
    settle();
    // Collected, the object ends: reported gone, once.
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_OK);
    CHECK(space_copy_in(&first->space, &event, EVENTS, sizeof event) == VX_OK);
    CHECK(event.kind == (VX_KIND_PENDING | VX_EVENT_GONE));
    CHECK(CALL(close, e) == VX_OK);
    settle();
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_OK);
    CHECK(space_copy_in(&first->space, &event, EVENTS, sizeof event) == VX_OK);
    CHECK(event.kind == (VX_KIND_ENDPOINT | VX_EVENT_GONE));
}

// ---- donation (M01-4 §7) ----

static unsigned priority_of(struct thread *t)
{
    return atomic_load(&t->priority);
}

// A server of this priority that has taken the call of a fresh caller.
static struct thread *server_of(uint64_t e, unsigned priority)
{
    struct thread *t = enter_at(first, priority);
    CHECK(CALL(recv, e, OUT(1)) == WAIT_BLOCKED);
    leave(t);
    return t;
}

static void test_donation_inversion(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct thread *server = server_of(e, LOW);
    struct thread *high = client_at(e, 2, 1, HIGH + 3, 0);
    CHECK(priority_of(server) == LOW); // queued: nobody yet
    CHECK(resume(server) == VX_OK);
    CHECK(priority_of(server) == HIGH + 3);
    uint64_t token = received(OUT(1)).token;
    // The middle one does not get the core while the server works for high.
    struct thread *middle = spawn(first, HIGH);
    CHECK(sched_start(middle));
    CHECK(sched_next() == server);
    CHECK(CALL(reply, token, word_msg(1, 0)) == VX_OK);
    CHECK(priority_of(server) == LOW);
    CHECK(sched_next() == high);
    finish(high);
    finish(middle);
    finish(server);
}

static void test_donation_chain(void)
{
    boot();
    uint64_t e = new_endpoint(), f = new_endpoint();
    struct thread *back = server_of(f, LOW);
    struct thread *mid = server_of(e, LOW);
    struct thread *a = client_at(e, 2, 1, HIGH, 0);
    CHECK(resume(mid) == VX_OK && priority_of(mid) == HIGH);
    uint64_t token = received(OUT(1)).token;
    // The middle server calls on: what it has goes along.
    CHECK(CALL(call, f, word_msg(3, 1), OUT(3)) == WAIT_BLOCKED);
    leave(mid);
    CHECK(resume(back) == VX_OK && priority_of(back) == HIGH);
    uint64_t second = received(OUT(1)).token;
    // Another donor to the middle one reaches the end of the chain.
    struct thread *b = client_at(e, 4, 2, HIGH + 4, 0);
    CHECK(priority_of(back) == HIGH); // queued: nobody
    CHECK(space_copy_out(&first->space, OUT(6), &(uint32_t){0}, 4) == VX_OK);
    struct thread *w = enter_at(first, HIGH + 5);
    CHECK(CALL(addr_wait, OUT(6), 0, 0, 0, mid->id) == WAIT_BLOCKED);
    leave(w);
    CHECK(priority_of(mid) == HIGH + 5 && priority_of(back) == HIGH + 5);
    thread_cancel(w, false);
    CHECK(priority_of(mid) == HIGH && priority_of(back) == HIGH);
    CHECK(resume(w) == VX_CANCELED);
    finish(w);
    run(back);
    CHECK(CALL(reply, second, word_msg(1, 0)) == VX_OK);
    CHECK(priority_of(back) == LOW && priority_of(mid) == HIGH);
    CHECK(resume(mid) == VX_OK);
    CHECK(CALL(reply, token, word_msg(1, 0)) == VX_OK);
    CHECK(priority_of(mid) == LOW);
    finish(a);
    finish(b);
    finish(mid);
    finish(back);
}

// Two that call each other, then a donor from outside: bounded.
static void test_donation_cycle(void)
{
    boot();
    CHECK(space_copy_out(&first->space, OUT(6), &(uint32_t){0}, 4) == VX_OK);
    struct thread *a = enter_at(first, HIGH);
    struct thread *b = enter_at(first, HIGH + 1);
    CHECK(CALL(addr_wait, OUT(6), 0, 0, 0, a->id) == WAIT_BLOCKED);
    leave(b);
    run(a);
    CHECK(priority_of(a) == HIGH + 1);
    CHECK(CALL(addr_wait, OUT(6), 0, 0, 0, b->id) == WAIT_BLOCKED);
    leave(a);
    CHECK(priority_of(b) == HIGH + 1);
    struct thread *c = enter_at(first, HIGH + 3);
    CHECK(CALL(addr_wait, OUT(6), 0, 0, 0, a->id) == WAIT_BLOCKED);
    leave(c);
    CHECK(priority_of(a) == HIGH + 3 && priority_of(b) == HIGH + 3);
    CHECK(CALL(addr_wake, OUT(6), 10) == VX_OK && RESULT == 3);
    CHECK(priority_of(a) >= HIGH && priority_of(c) == HIGH + 3);
    CHECK(!a->blocked_on && !b->blocked_on && !c->blocked_on);
    CHECK(list_empty(&a->donors) && list_empty(&b->donors));
    CHECK(priority_of(a) == HIGH && priority_of(b) == HIGH + 1);
    finish(a);
    finish(b);
    finish(c);
}

// The holder ends with more donors than one step detaches.
static void test_donation_holder_exits(void)
{
    boot();
    CHECK(space_copy_out(&first->space, OUT(6), &(uint32_t){0}, 4) == VX_OK);
    struct thread *holder = spawn(first, LOW - 1);
    CHECK(object_hold(&holder->object));
    object_drop(&holder->object);
    static struct thread *t[DETACH_STEP + 10];
    for (int i = 0; i < DETACH_STEP + 10; i++) {
        t[i] = enter(first);
        CHECK(CALL(addr_wait, OUT(6), 0, 0, 0, holder->id) == WAIT_BLOCKED);
        leave(t[i]);
    }
    CHECK(priority_of(holder) == HIGH);
    // Its own context changes: the donors still count.
    donate_base(holder, LOW);
    CHECK(priority_of(holder) == HIGH);
    thread_kill(holder);
    int left = 0;
    for (int i = 0; i < DETACH_STEP + 10; i++)
        left += t[i]->blocked_on != nullptr;
    CHECK(left == 10);
    settle();
    for (int i = 0; i < DETACH_STEP + 10; i++) {
        CHECK(!t[i]->blocked_on);
        finish(t[i]);
    }
    // A donation to one that has ended is nothing.
    struct thread *w = enter(first);
    CHECK(CALL(addr_wait, OUT(6), 0, host_now + MS, 0, holder->id) == WAIT_BLOCKED);
    CHECK(!w->blocked_on);
    finish(w);
    object_drop(&holder->object);
    settle();
}

// ---- handover (M01-4 §4.6) ----

static void test_handover(void)
{
    boot();
    uint64_t e = new_endpoint();
    struct thread *server = server_of(e, HIGH);
    struct thread *a = enter(first);
    struct thread *other = spawn(first, HIGH); // queued ahead of what is woken
    CHECK(sched_start(other));
    CHECK(sched_current() == a);
    CHECK(CALL(call, e, word_msg(2, 1), OUT(2)) == WAIT_BLOCKED);
    CHECK(sched_next() == server);
    CHECK(resume(server) == VX_OK);
    CHECK(CALL(reply_recv, received(OUT(1)).token, word_msg(1, 0), e, OUT(1)) == WAIT_BLOCKED);
    CHECK(sched_next() == a);
    CHECK(resume(a) == VX_OK);
    finish(a);
    finish(other);
    finish(server);
}

// ---- calls the kernel makes ----

static unsigned finished;
static uint32_t finished_status;
static uint64_t finished_word, finished_context;

static uint32_t verdict(const struct vx_msg *reply)
{
    return reply->tag <= 1 ? VX_OK : VX_INVALID;
}

static void done(struct ipc_call *c, uint32_t status, const struct vx_msg *reply)
{
    finished++;
    finished_status = status;
    finished_word = reply->tag;
    finished_context = c->context[0];
}

static const struct ipc_kernel_ops kernel_ops = {verdict, done, nullptr};

static void release_nothing(struct notice *n)
{
    n->word[2]++;
}

static void test_kernel(void)
{
    boot();
    uint64_t e = new_endpoint(), s = new_signal();
    struct endpoint *object = endpoint_of(e);
    struct vx_msg m = message(VX_TAG_FAULT, 2, 0, 5, 0, 0);
    uint64_t context[4] = {123};
    finished = 0;
    CHECK(ipc_kernel_call(object, 9, &m, first->account, &kernel_ops, context, object_of(s),
                          VX_R_GRANT | VX_R_SIGNAL_RAISE) == VX_OK);
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK);
    struct vx_received r = received(OUT(1));
    CHECK(r.flags == VX_RECEIVED_KERNEL && r.cookie == 9 && r.token && r.msg.handles == 1 &&
          r.msg.word[0] == 5 && CALL(signal_raise, r.msg.word[1], 1) == VX_OK);
    m = message(2, 0, 0, 0, 0, 0);
    put(IN(1), &m);
    CHECK(CALL(reply, r.token, IN(1)) == VX_INVALID && !finished);
    m.tag = 1;
    put(IN(1), &m);
    CHECK(CALL(reply, r.token, IN(1)) == VX_OK);
    CHECK(finished == 1 && finished_status == VX_OK && finished_word == 1 &&
          finished_context == 123);

    m = message(VX_TAG_PAGE_WANTED, 1, 0, 1, 0, 0);
    CHECK(ipc_kernel_call(object, 9, &m, first->account, &kernel_ops, context, nullptr, 0) ==
          VX_OK);
    CHECK(CALL(close, take(e, 1)) == VX_OK);
    CHECK(finished == 2 && finished_status == VX_CANCELED);
    CHECK(ipc_kernel_call(object, 9, &m, first->account, &kernel_ops, context, nullptr, 0) ==
          VX_OK);

    static struct notice n = {.tag = VX_TAG_DOMAIN_GONE,
                              .words = 1,
                              .cookie = 4,
                              .word = {8},
                              .release = release_nothing};
    CHECK(endpoint_post(object, &n));
    CHECK(CALL(recv, e, OUT(1), 1) == VX_OK && received(OUT(1)).msg.word[0] == 8 && n.word[2] == 1);
    CHECK(endpoint_post(object, &n));
    CHECK(object_hold(&object->object));
    CHECK(CALL(close, e) == VX_OK);
    settle();
    CHECK(finished == 3 && finished_status == VX_REVOKED && n.word[2] == 2);
    object_drop(&object->object);
    settle();
}

int main(void)
{
    test_round_trip();
    test_reply_recv();
    test_create_statuses();
    send_statuses(VX_OP_call);
    send_statuses(VX_OP_call_start);
    test_no_frames();
    test_pending();
    test_recv_statuses();
    test_reply_statuses();
    test_transfer();
    test_transfer_sync();
    test_transfer_domain();
    test_badge();
    test_notices_short();
    test_duty();
    test_priority_order();
    test_many_gone();
    test_endpoint_end();
    test_reap();
    test_balance();
    test_sources();
    test_donation_inversion();
    test_donation_chain();
    test_donation_cycle();
    test_donation_holder_exits();
    test_handover();
    test_kernel();
    return TEST_RESULT();
}
