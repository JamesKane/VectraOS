// SPDX-License-Identifier: BSD-2-Clause
// Fault calls, domain watch and info and the debugger's stop (M01-1 §3.4,
// M02-1 §4.1, §4.7), through the system calls against the host machine: every
// status of each, and kill, resume and lost calls against them.
#include <kbase/debug.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/random.h>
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
#define ALL_DOMAIN                                                                                 \
    (VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL | VX_R_DOMAIN_MAP |                \
     VX_R_DOMAIN_SPAWN)

static struct domain *first;
static struct thread *boss; // runs whenever nothing above it can
static uint64_t own_domain, buffers;

#define OUT(i) (buffers + (i) * PAGE_SIZE)
#define IN(i) (OUT(i) + 1024)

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
#define RESULT2 (sched_current()->regs.r[9])
#define RESULT3 (sched_current()->regs.r[10])
#define RESULT4 (sched_current()->regs.r[11])

static bool blocked(struct thread *t)
{
    return atomic_load(&t->state) == THREAD_BLOCKED;
}

static bool exited(struct thread *t)
{
    return atomic_load(&t->state) == THREAD_EXITED;
}

static void run(struct thread *t)
{
    for (int i = 0; i < 2000 && sched_current() != t; i++) {
        sched_give_way();
        sched_next();
    }
    CHECK(sched_current() == t);
}

static void boot(unsigned cores)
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
    sched_init(cores);
    host_core = 0;
    host_now = MS;
    CHECK(domain_first(48 * MIB, &first) == VX_OK);
    boss = spawn(first, LOW);
    CHECK(sched_start(boss) && sched_next() == boss);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object, ALL_DOMAIN, &own_domain) == VX_OK);
    CHECK(CALL(mem_create, 0, 0, BUFFERS) == VX_OK);
    uint64_t memory = RESULT;
    CHECK(CALL(map, own_domain, memory, 0, BUFFERS * PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE) ==
          VX_OK);
    buffers = RESULT;
}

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

static void finish(struct thread *t)
{
    if (!exited(t)) {
        thread_kill(t);
        if (sched_current() == t)
            sched_next();
    }
    CHECK(exited(t));
    object_drop(&t->object);
}

static uint64_t install(struct object *o, uint32_t rights)
{
    uint64_t value = 0;
    CHECK(object_hold(o));
    CHECK(handle_install(&first->handles, o, rights, &value) == VX_OK);
    return value;
}

static uint64_t weaker(uint64_t handle, uint64_t rights)
{
    CHECK(CALL(copy, handle, rights) == VX_OK);
    return RESULT;
}

static void close_handle(uint64_t h)
{
    CHECK(CALL(close, h) == VX_OK);
    settle();
}

static uint64_t new_endpoint(void)
{
    CHECK(CALL(endpoint_create, 0) == VX_OK);
    return RESULT;
}

// A child of the first domain, and a handle to it with all its rights.
static struct domain *child(uint64_t budget, uint64_t *handle)
{
    struct domain *d;
    CHECK(domain_new(first, 0, HIGH, budget, &d) == VX_OK);
    *handle = install(&d->object, ALL_DOMAIN);
    return d;
}

// The child's death is over and seen.
static void expect_end(uint64_t handle, uint32_t cause, uint64_t code)
{
    settle();
    CHECK(CALL(domain_info, handle) == VX_OK);
    CHECK(RESULT == code && RESULT2 == cause);
}

static struct vx_received received(unsigned i)
{
    struct vx_received r;
    CHECK(space_copy_in(&first->space, &r, OUT(i), sizeof r) == VX_OK);
    return r;
}

static void message(unsigned i, uint64_t tag, unsigned words, unsigned handles, uint64_t w0)
{
    struct vx_msg m = {.tag = tag, .words = words, .handles = handles, .word = {w0}};
    CHECK(space_copy_out(&first->space, IN(i), &m, sizeof m) == VX_OK);
}

// ---- domain_info ----

static void test_info(void)
{
    boot(1);
    uint64_t h;
    struct domain *d = child(MIB, &h);
    CHECK(CALL(domain_info, h) == VX_OK && !RESULT && RESULT2 == VX_CAUSE_LIVE && RESULT4 > 0);
    uint64_t pages = RESULT4;
    CHECK(CALL(domain_info, 0x123456789) == VX_BAD_HANDLE);
    uint64_t blind = weaker(h, VX_R_MANAGE);
    CHECK(CALL(domain_info, blind) == VX_NO_RIGHTS);
    CHECK(CALL(domain_kill, h, 9) == VX_OK);
    settle();
    // Its account has gone back to the parent: the pages are those of the end.
    CHECK(CALL(domain_info, h) == VX_OK);
    CHECK(RESULT == 9 && RESULT2 == VX_CAUSE_KILLED && RESULT4 == pages);
    object_drop(&d->object);
}

// ---- faults ----

#define FAR UINT64_C(0x1234567000)
#define LOST (VX_END_FAULT | FAR)

struct faulty {
    uint64_t domain_handle, endpoint;
    struct domain *domain;
    struct thread *server, *thread;
};

// A child bound to a new endpoint, a server waiting on it, and a thread of the
// child that has faulted.
static struct faulty fault_on(uint64_t va, unsigned access)
{
    struct faulty f;
    f.domain = child(MIB, &f.domain_handle);
    f.endpoint = new_endpoint();
    CHECK(CALL(fault_bind, f.domain_handle, f.endpoint, 77) == VX_OK);
    f.server = enter(first);
    CHECK(CALL(recv, f.endpoint, OUT(0), 0, 0) == WAIT_BLOCKED);
    leave(f.server);
    f.thread = enter(f.domain);
    f.thread->syndrome[0] = 0xAB;
    thread_fault(va, access, 0x111000);
    CHECK(blocked(f.thread));
    CHECK(sched_next() == f.server);
    CHECK(again() == VX_OK);
    return f;
}

static void fault_done(struct faulty *f)
{
    finish(f->server);
    finish(f->thread);
    close_handle(f->endpoint);
    close_handle(f->domain_handle);
    object_drop(&f->domain->object);
    settle();
}

static uint32_t verdict(uint64_t token, uint64_t tag, unsigned words, uint64_t w0)
{
    message(1, tag, words, 0, w0);
    return CALL(reply, token, IN(1));
}

static void test_fault_bind(void)
{
    boot(1);
    uint64_t h;
    struct domain *d = child(MIB, &h);
    uint64_t e = new_endpoint();
    CHECK(CALL(fault_bind, 0x123456789, e, 0) == VX_BAD_HANDLE);
    CHECK(CALL(fault_bind, h, 0x123456789, 0) == VX_BAD_HANDLE);
    CHECK(CALL(fault_bind, e, e, 0) == VX_BAD_HANDLE);
    CHECK(CALL(fault_bind, h, h, 0) == VX_BAD_HANDLE);
    CHECK(CALL(fault_bind, weaker(h, VX_R_INSPECT), e, 0) == VX_NO_RIGHTS);
    CHECK(CALL(fault_bind, h, weaker(e, VX_R_ENDPOINT_CALL), 0) == VX_NO_RIGHTS);
    struct endpoint *gone;
    CHECK(endpoint_new(first->account, &gone) == VX_OK);
    uint64_t dead = install(&gone->object, VX_R_ENDPOINT_REPLY);
    object_end(&gone->object);
    CHECK(CALL(fault_bind, h, dead, 0) == VX_REVOKED);
    object_drop(&gone->object);
    CHECK(CALL(fault_bind, h, e, 3) == VX_OK);
    CHECK(CALL(fault_bind, h, 0, 0) == VX_OK); // unbound: the fault ends it
    struct thread *t = enter(d);
    thread_fault(FAR, VX_MAP_READ, 0);
    CHECK(sched_next() != t);
    expect_end(h, VX_CAUSE_FAULT, LOST);
    CHECK(exited(t));
    object_drop(&t->object);
    object_drop(&d->object);
}

static void test_fault_call(void)
{
    boot(1);
    struct faulty f = fault_on(FAR + 8, VX_MAP_WRITE);
    struct vx_received r = received(0);
    CHECK(r.flags == VX_RECEIVED_KERNEL && r.cookie == 77 && r.token);
    CHECK(r.msg.tag == VX_TAG_FAULT && r.msg.words == 9 && r.msg.handles == 1);
    CHECK(r.msg.word[0] == f.thread->id && r.msg.word[1] == VX_FAULT_UNMAPPED);
    CHECK(r.msg.word[2] == FAR + 8 && r.msg.word[3] == 0x111000);
    CHECK(r.msg.word[4] == USER_BASE + MIB && r.msg.word[5] == 0xAB && r.msg.word[7] == 1);
    uint64_t thread = r.msg.word[8];
    CHECK(CALL(info, thread) == VX_OK && RESULT == VX_KIND_THREAD);
    CHECK(RESULT2 == (VX_R_GRANT | VX_R_INSPECT | VX_R_DEBUG));
    // What is no verdict leaves the token.
    CHECK(verdict(r.token, 4, 0, 0) == VX_INVALID);
    CHECK(verdict(r.token, VX_VERDICT_RESUME, 1, 0) == VX_INVALID);
    CHECK(verdict(r.token, VX_VERDICT_RESUME, 1, VX_USER_HIGH) == VX_INVALID);
    message(1, VX_VERDICT_RETRY, 1, 1, thread);
    CHECK(CALL(reply, r.token, IN(1)) == VX_INVALID);
    CHECK(blocked(f.thread));
    uint64_t pc = f.thread->regs.r[13];
    CHECK(verdict(r.token, VX_VERDICT_RETRY, 0, 0) == VX_OK);
    CHECK(!blocked(f.thread) && !f.thread->fault && f.thread->regs.r[13] == pc);
    close_handle(thread);
    // A second fault of the same thread: resumed elsewhere.
    run(f.thread);
    thread_fault(FAR, VX_MAP_READ, 0);
    leave(f.thread);
    run(f.server);
    CHECK(CALL(recv, f.endpoint, OUT(0), 1, 0) == VX_OK);
    r = received(0);
    CHECK(r.msg.word[7] == 0);
    close_handle(r.msg.word[8]);
    CHECK(verdict(r.token, VX_VERDICT_RESUME, 1, 0x222000) == VX_OK);
    CHECK(f.thread->regs.r[13] == 0x222000);
    CHECK(CALL(domain_info, f.domain_handle) == VX_OK && RESULT2 == VX_CAUSE_LIVE);
    fault_done(&f);
}

static void test_fault_verdicts(void)
{
    // End the thread, with another left: the domain lives.
    boot(1);
    struct faulty f = fault_on(FAR, VX_MAP_READ);
    struct thread *other = spawn(f.domain, LOW);
    CHECK(object_hold(&other->object));
    object_drop(&other->object);
    CHECK(sched_start(other));
    CHECK(verdict(received(0).token, VX_VERDICT_END_THREAD, 0, 0) == VX_OK);
    settle();
    CHECK(exited(f.thread) && !exited(other));
    CHECK(CALL(domain_info, f.domain_handle) == VX_OK && RESULT2 == VX_CAUSE_LIVE);
    finish(other);
    fault_done(&f);

    // The last thread: not reported as a clean exit.
    boot(1);
    f = fault_on(FAR, VX_MAP_READ);
    CHECK(verdict(received(0).token, VX_VERDICT_END_THREAD, 0, 0) == VX_OK);
    expect_end(f.domain_handle, VX_CAUSE_EXIT, LOST);
    fault_done(&f);

    boot(1);
    f = fault_on(FAR, VX_MAP_READ);
    CHECK(verdict(received(0).token, VX_VERDICT_END_DOMAIN, 1, 55) == VX_OK);
    expect_end(f.domain_handle, VX_CAUSE_FAULT, 55);
    CHECK(exited(f.thread));
    fault_done(&f);
}

static void test_fault_lost(void)
{
    // The token closed unanswered.
    boot(1);
    struct faulty f = fault_on(FAR, VX_MAP_READ);
    close_handle(received(0).token);
    expect_end(f.domain_handle, VX_CAUSE_FAULT, LOST);
    CHECK(exited(f.thread));
    fault_done(&f);

    // The endpoint ends with the call still queued.
    boot(1);
    uint64_t h;
    struct domain *d = child(MIB, &h);
    uint64_t e = new_endpoint();
    CHECK(CALL(fault_bind, h, e, 1) == VX_OK);
    struct thread *t = enter(d);
    thread_fault(FAR, VX_MAP_READ, 0);
    leave(t);
    close_handle(e);
    expect_end(h, VX_CAUSE_FAULT, LOST);
    CHECK(exited(t));
    object_drop(&t->object);
    // And one that has ended already is as if there were none.
    object_drop(&d->object);
    d = child(MIB, &h);
    e = new_endpoint();
    CHECK(CALL(fault_bind, h, e, 1) == VX_OK);
    close_handle(e);
    t = enter(d);
    thread_fault(FAR, VX_MAP_READ, 0);
    sched_next();
    expect_end(h, VX_CAUSE_FAULT, LOST);
    object_drop(&t->object);
    object_drop(&d->object);

    // No room for the record.
    boot(1);
    d = child(64 * 1024, &h);
    e = new_endpoint();
    CHECK(CALL(fault_bind, h, e, 1) == VX_OK);
    t = enter(d);
    CHECK(account_charge(d->account, account_limit(d->account) - account_used(d->account)) ==
          VX_OK);
    uint64_t taken = account_limit(d->account) - account_used(d->account);
    CHECK(!taken);
    thread_fault(FAR, VX_MAP_READ, 0);
    CHECK(!blocked(t));
    CHECK(d->cause == VX_CAUSE_FAULT && d->end_code == LOST);
}

static void test_fault_kill(void)
{
    // The faulting thread dies with its call taken: the server is told, and its
    // reply refused.
    boot(1);
    struct faulty f = fault_on(FAR, VX_MAP_READ);
    struct vx_received r = received(0);
    CHECK(CALL(domain_kill, f.domain_handle, 3) == VX_OK);
    expect_end(f.domain_handle, VX_CAUSE_KILLED, 3);
    CHECK(exited(f.thread) && !f.thread->fault);
    CHECK(verdict(r.token, VX_VERDICT_END_DOMAIN, 1, 8) == VX_REVOKED);
    CHECK(CALL(recv, f.endpoint, OUT(2), 1, 0) == VX_OK);
    CHECK(received(2).msg.tag == VX_TAG_CALL_GONE && received(2).msg.word[0] == r.token);
    expect_end(f.domain_handle, VX_CAUSE_KILLED, 3);
    fault_done(&f);

    // And with it still queued: nothing is delivered.
    boot(1);
    uint64_t h;
    struct domain *d = child(MIB, &h);
    uint64_t e = new_endpoint();
    CHECK(CALL(fault_bind, h, e, 1) == VX_OK);
    struct thread *t = enter(d);
    thread_fault(FAR, VX_MAP_READ, 0);
    leave(t);
    CHECK(CALL(domain_kill, h, 3) == VX_OK);
    expect_end(h, VX_CAUSE_KILLED, 3);
    CHECK(CALL(recv, e, OUT(0), 1, 0) == VX_WOULD_BLOCK);
    CHECK(exited(t));
    object_drop(&t->object);
    object_drop(&d->object);
}

// ---- domain_watch ----

static struct vx_received notice(uint64_t endpoint)
{
    CHECK(CALL(recv, endpoint, OUT(0), 1, 0) == VX_OK);
    return received(0);
}

static void test_watch(void)
{
    boot(1);
    uint64_t h;
    struct domain *d = child(MIB, &h);
    uint64_t e = new_endpoint();
    CHECK(CALL(domain_watch, 0x123456789, e, 0) == VX_BAD_HANDLE);
    CHECK(CALL(domain_watch, h, 0x123456789, 0) == VX_BAD_HANDLE);
    CHECK(CALL(domain_watch, h, h, 0) == VX_BAD_HANDLE);
    CHECK(CALL(domain_watch, h, 0, 0) == VX_BAD_HANDLE);
    CHECK(CALL(domain_watch, weaker(h, VX_R_MANAGE), e, 0) == VX_NO_RIGHTS);
    CHECK(CALL(domain_watch, h, weaker(e, VX_R_ENDPOINT_CALL), 0) == VX_NO_RIGHTS);
    struct endpoint *gone;
    CHECK(endpoint_new(first->account, &gone) == VX_OK);
    uint64_t dead = install(&gone->object, VX_R_ENDPOINT_REPLY);
    object_end(&gone->object);
    CHECK(CALL(domain_watch, h, dead, 0) == VX_REVOKED);
    object_drop(&gone->object);

    CHECK(CALL(waitset_create, 0) == VX_OK);
    uint64_t set = RESULT;
    CHECK(CALL(waitset_watch, set, h, 1, 5) == VX_OK);
    CHECK(CALL(waitset_wait, set, OUT(3), 1, 1) == VX_WOULD_BLOCK);

    // More watchers than a step posts, some of whose endpoints end first.
    uint64_t used = account_used(first->account);
    uint64_t short_lived = new_endpoint();
    for (int i = 0; i < 20; i++)
        CHECK(CALL(domain_watch, h, short_lived, 100) == VX_OK);
    for (int i = 0; i < 70; i++)
        CHECK(CALL(domain_watch, h, e, (uint64_t)i) == VX_OK);
    close_handle(short_lived);
    for (int i = 0; i < 8; i++)
        CHECK(CALL(domain_watch, h, e, 70 + (uint64_t)i) == VX_OK);
    CHECK(CALL(recv, e, OUT(0), 1, 0) == VX_WOULD_BLOCK);
    CHECK(CALL(domain_kill, h, 6) == VX_OK);
    expect_end(h, VX_CAUSE_KILLED, 6);
    CHECK(CALL(waitset_wait, set, OUT(3), 1, 1) == VX_OK && RESULT == 1);
    // One each, in no order that is promised.
    bool heard[78] = {};
    for (int i = 0; i < 78; i++) {
        struct vx_received r = notice(e);
        CHECK(r.flags == VX_RECEIVED_KERNEL && !r.token && r.cookie < 78 && !heard[r.cookie]);
        heard[r.cookie % 78] = true;
        CHECK(r.msg.tag == VX_TAG_DOMAIN_GONE && r.msg.words == 3 && r.msg.word[0] == d->id);
        CHECK(r.msg.word[1] == VX_CAUSE_KILLED && r.msg.word[2] == 6);
    }
    CHECK(CALL(recv, e, OUT(0), 1, 0) == VX_WOULD_BLOCK);
    // Every record is given back.
    CHECK(account_used(first->account) <= used);

    // Already dead: at once.
    CHECK(CALL(domain_watch, h, e, 9) == VX_OK);
    CHECK(notice(e).cookie == 9);
    // A notice nobody takes goes with its endpoint.
    CHECK(CALL(domain_watch, h, e, 9) == VX_OK);
    close_handle(e);
    close_handle(set);
    CHECK(account_used(first->account) <= used);
    object_drop(&d->object);

    // The watcher's budget.
    d = child(64 * 1024, &h);
    struct thread *t = enter(d);
    CHECK(CALL(endpoint_create, 0) == VX_OK);
    uint64_t theirs = RESULT;
    uint64_t self;
    CHECK(object_hold(&d->object));
    CHECK(handle_install(&d->handles, &d->object, ALL_DOMAIN, &self) == VX_OK);
    uint32_t status = VX_OK;
    for (int i = 0; i < 2000 && status == VX_OK; i++)
        status = CALL(domain_watch, self, theirs, 0);
    CHECK(status == VX_BUDGET);
    // It watches itself to the end without a leak.
    finish(t);
    settle();
    CHECK(domain_is_dead(d));
    object_drop(&d->object);
}

// ---- the debugger ----

static struct vx_regs_arm64 regs_at(unsigned i)
{
    struct vx_regs_arm64 r;
    CHECK(space_copy_in(&first->space, &r, OUT(i), sizeof r) == VX_OK);
    return r;
}

static uint64_t stop_of(struct thread *t, uint64_t *thread_handle)
{
    *thread_handle = install(&t->object, VX_R_INSPECT | VX_R_DEBUG | VX_R_MANAGE);
    CHECK(CALL(debug_stop, *thread_handle) == VX_OK);
    return RESULT;
}

static void test_stop(void)
{
    boot(1);
    uint64_t h;
    struct domain *d = child(MIB, &h);
    struct thread *t = spawn(d, HIGH);
    CHECK(object_hold(&t->object));
    object_drop(&t->object);
    uint64_t th = install(&t->object, VX_R_GRANT | VX_R_INSPECT | VX_R_DEBUG);
    CHECK(CALL(debug_stop, 0x123456789) == VX_BAD_HANDLE);
    CHECK(CALL(debug_stop, h) == VX_BAD_HANDLE);
    CHECK(CALL(debug_stop, weaker(th, VX_R_INSPECT)) == VX_NO_RIGHTS);
    CHECK(CALL(debug_stop, th) == VX_OK);
    uint64_t stop = RESULT;
    CHECK(CALL(debug_stop, th) == VX_BUSY);
    CHECK(CALL(info, stop) == VX_NO_RIGHTS && CALL(copy, stop, 0) == VX_NO_RIGHTS);
    // Attenuating its handle does not let the thread go.
    CHECK(CALL(attenuate, stop, 0) == VX_OK && atomic_load(&t->stop));

    // Created and stopped, then started: held before it runs.
    CHECK(CALL(debug_get_regs, stop, OUT(1)) == VX_OK);
    CHECK(regs_at(1).pc == USER_BASE && regs_at(1).sp == USER_BASE + MIB);
    CHECK(sched_start(t));
    sched_give_way();
    CHECK(sched_next() != t && atomic_load(&t->state) == THREAD_STOPPED);
    CHECK(CALL(thread_info, th) == VX_OK && RESULT == VX_THREAD_BLOCKED);
    struct vx_regs_arm64 r = {.x = {1, 2, 3}, .sp = 0x300000, .pc = 0x400000, .tpidr = 0x500000};
    CHECK(space_copy_out(&first->space, OUT(2), &r, sizeof r) == VX_OK);
    CHECK(CALL(debug_set_regs, stop, OUT(2)) == VX_OK);
    CHECK(CALL(debug_get_regs, stop, OUT(1)) == VX_OK);
    CHECK(regs_at(1).x[2] == 3 && regs_at(1).pc == 0x400000 && regs_at(1).tpidr == 0x500000);
    CHECK(t->tls == 0x500000);
    CHECK(CALL(debug_get_regs, stop, 16) == VX_INVALID);
    CHECK(CALL(debug_get_regs, stop, OUT(1) + 4) == VX_INVALID);
    CHECK(CALL(debug_set_regs, stop, 16) == VX_INVALID);
    CHECK(CALL(debug_get_regs, th, OUT(1)) == VX_BAD_HANDLE);
    CHECK(CALL(debug_set_regs, 0x123456789, OUT(1)) == VX_BAD_HANDLE);

    close_handle(stop);
    CHECK(atomic_load(&t->state) == THREAD_READY && !atomic_load(&t->stop));
    run(t);
    CHECK(t->regs.r[13] == 0x400000);

    // Killed while held.
    run(t);
    CHECK(CALL(signal_create, 0) == VX_OK);
    uint64_t signal = RESULT;
    // A wait of its own: parked, but its registers are not to be set.
    CHECK(CALL(signal_wait, signal, 1, 0, 0) == WAIT_BLOCKED);
    leave(t);
    CHECK(CALL(debug_stop, th) == VX_OK);
    stop = RESULT;
    CHECK(CALL(debug_get_regs, stop, OUT(1)) == VX_OK);
    CHECK(CALL(debug_set_regs, stop, OUT(2)) == VX_BUSY);
    struct thread *helper = enter(d);
    CHECK(CALL(signal_raise, signal, 1) == VX_OK);
    finish(helper); // the core, picking again, holds the woken thread
    sched_give_way();
    CHECK(sched_next() != t && atomic_load(&t->state) == THREAD_STOPPED);
    CHECK(CALL(debug_set_regs, stop, OUT(2)) == VX_OK);
    thread_kill(t);
    CHECK(exited(t));
    CHECK(CALL(debug_get_regs, stop, OUT(1)) == VX_REVOKED);
    CHECK(CALL(debug_set_regs, stop, OUT(2)) == VX_REVOKED);
    CHECK(CALL(debug_read, stop, OUT(1), OUT(2), 1) == VX_REVOKED);
    close_handle(stop);
    CHECK(CALL(debug_stop, th) == VX_REVOKED);
    object_drop(&t->object);
    close_handle(th);
    object_drop(&d->object);
}

// A thread in user mode on another core is brought in by the kick.
static void test_stop_running(void)
{
    boot(2);
    uint64_t h, th;
    struct domain *d = child(MIB, &h);
    struct thread *t = spawn(d, HIGH);
    CHECK(object_hold(&t->object));
    object_drop(&t->object);
    CHECK(sched_start(t));
    host_core = 1;
    CHECK(sched_next() == t);
    host_core = 0;
    unsigned kicks = host_kicks[1];
    uint64_t stop = stop_of(t, &th);
    CHECK(host_kicks[1] == kicks + 1);
    CHECK(CALL(debug_get_regs, stop, OUT(1)) == VX_BUSY);
    CHECK(CALL(debug_set_regs, stop, OUT(1)) == VX_BUSY);
    host_core = 1;
    CHECK(sched_next() == nullptr && atomic_load(&t->state) == THREAD_STOPPED);
    host_core = 0;
    CHECK(CALL(debug_get_regs, stop, OUT(1)) == VX_OK);
    close_handle(stop);
    host_core = 1;
    CHECK(sched_next() == t);
    // Closed before the core has seen the mark: it runs on.
    host_core = 0;
    CHECK(CALL(debug_stop, th) == VX_OK);
    close_handle(RESULT);
    host_core = 1;
    CHECK(sched_next() == t);
    host_core = 0;
    // Held, then the domain is killed: the walk ends it.
    CHECK(CALL(debug_stop, th) == VX_OK);
    host_core = 1;
    CHECK(sched_next() == nullptr);
    host_core = 0;
    CHECK(CALL(domain_kill, h, 1) == VX_OK);
    expect_end(h, VX_CAUSE_KILLED, 1);
    CHECK(exited(t));
    object_drop(&t->object);
    object_drop(&d->object);
}

// A debugger whose domain dies lets go: the stop closes with its table.
static void test_stop_reaped(void)
{
    boot(1);
    uint64_t h, dh;
    struct domain *d = child(MIB, &h), *debugger = child(MIB, &dh);
    struct thread *t = spawn(d, LOW);
    CHECK(object_hold(&t->object));
    object_drop(&t->object);
    struct thread *g = enter(debugger);
    uint64_t theirs;
    CHECK(object_hold(&t->object));
    CHECK(handle_install(&debugger->handles, &t->object, VX_R_DEBUG, &theirs) == VX_OK);
    CHECK(CALL(debug_stop, theirs) == VX_OK);
    CHECK(sched_start(t));
    CALL(domain_exit, 0);
    sched_next();
    settle();
    CHECK(exited(g) && domain_is_dead(debugger) && !atomic_load(&t->stop));
    finish(t);
    object_drop(&g->object);
    object_drop(&d->object);
    object_drop(&debugger->object);
}

static void test_memory(void)
{
    boot(1);
    uint64_t h, th;
    struct domain *d = child(MIB, &h);
    struct thread *t = spawn(d, LOW);
    CHECK(object_hold(&t->object));
    object_drop(&t->object);
    CHECK(CALL(mem_create, 0, 0, 2) == VX_OK);
    uint64_t memory = RESULT;
    CHECK(CALL(map, h, memory, 0, PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE) == VX_OK);
    uint64_t rw = RESULT;
    CHECK(CALL(map, h, memory, PAGE_SIZE, PAGE_SIZE, 0, VX_MAP_READ) == VX_OK);
    uint64_t ro = RESULT;
    uint64_t stop = stop_of(t, &th);
    uint64_t words[2] = {11, 22}, back[2] = {0};
    CHECK(space_copy_out(&first->space, IN(0), words, sizeof words) == VX_OK);
    CHECK(CALL(debug_write, stop, rw, IN(0), 2) == VX_OK);
    CHECK(CALL(debug_read, stop, rw, IN(1), 2) == VX_OK);
    CHECK(space_copy_in(&first->space, back, IN(1), sizeof back) == VX_OK);
    CHECK(back[0] == 11 && back[1] == 22);
    CHECK(CALL(debug_read, stop, ro, IN(1), 2) == VX_OK);
    CHECK(CALL(debug_write, stop, ro, IN(0), 2) == VX_INVALID);
    CHECK(CALL(debug_read, stop, FAR, IN(1), 1) == VX_INVALID);
    CHECK(CALL(debug_write, stop, FAR, IN(0), 1) == VX_INVALID);
    CHECK(CALL(debug_read, stop, rw, 16, 1) == VX_INVALID);
    CHECK(CALL(debug_write, stop, rw, 16, 1) == VX_INVALID);
    CHECK(CALL(debug_read, stop, rw, IN(1), 33) == VX_INVALID);
    CHECK(CALL(debug_write, stop, rw, IN(0), 33) == VX_INVALID);
    CHECK(CALL(debug_read, stop, rw, IN(1), 0) == VX_OK);
    CHECK(CALL(debug_read, th, rw, IN(1), 1) == VX_BAD_HANDLE);
    CHECK(CALL(debug_write, 0x123456789, rw, IN(0), 1) == VX_BAD_HANDLE);
    close_handle(stop);
    finish(t);
    object_drop(&d->object);
}

// What debug_stop answers when there is no room.
static void test_stop_budget(void)
{
    boot(1);
    uint64_t h;
    struct domain *d = child(64 * 1024, &h);
    struct thread *t = enter(d);
    struct thread *other = spawn(d, LOW);
    CHECK(object_hold(&other->object));
    object_drop(&other->object);
    uint64_t theirs;
    CHECK(object_hold(&other->object));
    CHECK(handle_install(&d->handles, &other->object, VX_R_DEBUG, &theirs) == VX_OK);
    uint64_t taken = account_limit(d->account) - account_used(d->account);
    CHECK(account_charge(d->account, taken) == VX_OK);
    CHECK(CALL(debug_stop, theirs) == VX_BUDGET);
    CHECK(!atomic_load(&other->stop));
    account_uncharge(d->account, taken);
    CHECK(CALL(debug_stop, theirs) == VX_OK);
    finish(t);
    finish(other);
    object_drop(&d->object);
}

// ---- no frames ----

// Each operation here that can need a frame, with none to be had: NO_MEMORY,
// which no program can bring about, since a budget never promises more frames
// than there are.
static void test_no_frames(void)
{
    boot(1);
    CHECK(CALL(random_add, OUT(0), 4) == VX_OK);
    random_add("seed", 4, true);
    uint64_t e = new_endpoint();
    CHECK(CALL(mem_create, e, 1, 1 << 20, VX_MEM_PAGED) == VX_OK);
    uint64_t paged = RESULT;
    CHECK(CALL(mem_create, 0, 0, 1) == VX_OK);
    uint64_t source = RESULT;
    CHECK(CALL(counter_create, 0) == VX_OK);
    uint64_t counter = RESULT;
    CHECK(CALL(waitset_create, 0) == VX_OK);
    uint64_t set = RESULT;
    struct thread *t = spawn(first, LOW);
    uint64_t thread = install(&t->object, VX_R_DEBUG);
    CHECK(CALL(debug_stop, thread) == VX_OK);
    uint64_t stop = RESULT;
    message(1, 0, 1, 0, 1);
    CHECK(CALL(call_start, e, IN(1)) == VX_OK);
    uint64_t pending = RESULT;
    CHECK(CALL(recv, e, OUT(2), 1, 0) == VX_OK);
    uint64_t token = received(2).token;

    // Never touched: whoever looks at it needs a frame.
    CHECK(CALL(mem_create, 0, 0, 1) == VX_OK);
    CHECK(CALL(map, own_domain, RESULT, 0, PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE) == VX_OK);
    uint64_t fresh = RESULT;
    while (frame_alloc(0)) {
    }
    CHECK(CALL(mem_supply, paged, 0, source, 0, 1) == VX_NO_MEMORY);
    CHECK(CALL(mem_fail, paged, UINT64_C(900000) * PAGE_SIZE, 1) == VX_NO_MEMORY);
    CHECK(CALL(mem_dirty, paged, 0, 1, fresh) == VX_NO_MEMORY);
    CHECK(CALL(recv, e, fresh, 1, 0) == VX_NO_MEMORY);
    CHECK(CALL(reply, token, fresh) == VX_NO_MEMORY);
    CHECK(CALL(reply_recv, token, IN(1), e, fresh, 1, 0) == VX_NO_MEMORY);
    CHECK(CALL(call_result, pending, fresh) == VX_NO_MEMORY);
    CHECK(CALL(waitset_wait, set, fresh, 1, 1, 0) == VX_NO_MEMORY);
    CHECK(CALL(log_write, 1, fresh, 4) == VX_NO_MEMORY);
    CHECK(CALL(random_read, fresh, 4) == VX_NO_MEMORY);
    CHECK(CALL(debug_get_regs, stop, fresh) == VX_NO_MEMORY);
    CHECK(CALL(debug_set_regs, stop, fresh) == VX_NO_MEMORY);
    CHECK(CALL(debug_read, stop, fresh, OUT(3), 1) == VX_NO_MEMORY);
    CHECK(CALL(debug_write, stop, fresh, OUT(3), 1) == VX_NO_MEMORY);
    // The first watch's record.
    CHECK(CALL(domain_watch, own_domain, e, 1) == VX_NO_MEMORY);
    // A handle table that needs another frame.
    uint32_t slot, status;
    while ((status = handle_reserve(&first->handles, 1, &slot)) == VX_OK) {
    }
    CHECK(status == VX_NO_MEMORY);
    CHECK(CALL(badge_create, e, 1) == VX_NO_MEMORY);
    CHECK(CALL(counter_page, counter) == VX_NO_MEMORY);
    CHECK(CALL(debug_stop, thread) == VX_NO_MEMORY);
}

int main(void)
{
    test_info();
    test_fault_bind();
    test_fault_call();
    test_fault_verdicts();
    test_fault_lost();
    test_fault_kill();
    test_watch();
    test_stop();
    test_stop_running();
    test_stop_reaped();
    test_memory();
    test_stop_budget();
    test_no_frames();
    return TEST_RESULT();
}
