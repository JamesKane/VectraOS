// SPDX-License-Identifier: BSD-2-Clause
// Paged memory, page requests, the pager operations and pinned outputs, through
// the system calls against the host machine (M01-3 §7). Races are scripted: a
// call is stepped by hand while another thread gets in between.
#include <kbase/ipc.h>
#include <kbase/pager.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <rt/test.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)
#define LOW 5
#define HIGH 6
#define BUFFERS 16
#define PAGES 200
#define COOKIE 77
#define RW (VX_MAP_READ | VX_MAP_WRITE)

static struct domain *first;
static struct thread *boss; // the pager: runs whenever nothing above it can
static uint64_t own_domain, buffers;
static uint64_t endpoint, paged, paged_va, source, source_va;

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

static bool blocked(struct thread *t)
{
    return atomic_load(&t->state) == THREAD_BLOCKED;
}

// One pass of the current thread's call: true if it is to run again.
static bool step(void)
{
    struct thread *t = sched_current();
    uint64_t before = t->regs.r[12];
    syscall();
    return !blocked(t) && t->regs.r[12] != before;
}

static uint32_t again(void)
{
    struct thread *t = sched_current();
    for (int i = 0; i < 100000 && step(); i++) {
    }
    return blocked(t) ? WAIT_BLOCKED : (uint32_t)t->regs.r[7];
}

static void set(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4,
                uint64_t a5)
{
    struct thread *t = sched_current();
    uint64_t in[7] = {number, a0, a1, a2, a3, a4, a5};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
}

static uint32_t sys(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                    uint64_t a4, uint64_t a5)
{
    set(number, a0, a1, a2, a3, a4, a5);
    return again();
}

#define SYS6(op, a, b, c, d, e, f, ...) sys(VX_OP_##op, a, b, c, d, e, f)
#define CALL(op, ...) SYS6(op, __VA_ARGS__, 0, 0, 0, 0, 0, 0)
#define SET6(op, a, b, c, d, e, f, ...) set(VX_OP_##op, a, b, c, d, e, f)
#define SET(op, ...) SET6(op, __VA_ARGS__, 0, 0, 0, 0, 0, 0)
#define RESULT (sched_current()->regs.r[8])

static void run(struct thread *t)
{
    for (int i = 0; i < 2000 && sched_current() != t; i++) {
        sched_give_way();
        sched_next();
    }
    CHECK(sched_current() == t);
}

static struct thread *enter_at(struct domain *d, unsigned priority)
{
    struct thread *t = spawn(d, priority);
    CHECK(sched_start(t));
    run(t);
    return t;
}

static struct thread *enter(void)
{
    return enter_at(first, HIGH);
}

static void leave(struct thread *t)
{
    CHECK(blocked(t));
    CHECK(sched_next() != t);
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

// The current thread ends what it was doing and goes; the boss runs.
static void gone(struct thread *t)
{
    finish(t);
    run(boss);
}

static struct object *object_of(uint64_t handle)
{
    PINNED p = {0};
    CHECK(handle_get(&first->handles, handle, UINT32_MAX, &p) == VX_OK);
    return p.object;
}

static struct memory *memory_of(uint64_t handle)
{
    return (struct memory *)object_of(handle);
}

static uint64_t slot_of(uint64_t handle, uint64_t page)
{
    struct memory *m = memory_of(handle);
    LOCKED(&m->lock);
    uint64_t *slot;
    CHECK(memory_slot(m, page, false, &slot) == VX_OK);
    return slot ? *slot : 0;
}

static uint64_t weaker(uint64_t handle, uint64_t rights)
{
    CHECK(CALL(copy, handle, rights) == VX_OK);
    return RESULT;
}

static uint64_t map_own(uint64_t memory, uint64_t pages, unsigned access)
{
    CHECK(CALL(map, own_domain, memory, 0, pages * PAGE_SIZE, 0, access) == VX_OK);
    return RESULT;
}

static void poke(uint64_t va, const void *from, size_t n)
{
    CHECK(space_copy_out(&first->space, va, from, n) == VX_OK);
}

static uint64_t peek(uint64_t va)
{
    uint64_t v = 0;
    CHECK(space_copy_in(&first->space, &v, va, sizeof v) == VX_OK);
    return v;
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
    host_now = 1000000;
    CHECK(domain_first(48 * MIB, &first) == VX_OK);
    boss = spawn(first, LOW);
    CHECK(sched_start(boss) && sched_next() == boss);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_MAP |
                             VX_R_DOMAIN_SPAWN,
                         &own_domain) == VX_OK);
    CHECK(CALL(mem_create, 0, 0, BUFFERS) == VX_OK);
    buffers = map_own(RESULT, BUFFERS, RW);
    CHECK(CALL(endpoint_create, 0) == VX_OK);
    endpoint = RESULT;
    CHECK(CALL(mem_create, endpoint, COOKIE, PAGES, VX_MEM_PAGED) == VX_OK);
    paged = RESULT;
    paged_va = map_own(paged, PAGES, RW);
    CHECK(CALL(mem_create, 0, 0, PAGES) == VX_OK);
    source = RESULT;
    source_va = map_own(source, PAGES, RW);
    for (uint64_t i = 0; i < PAGES; i++) {
        uint64_t v = 1000 + i;
        poke(source_va + i * PAGE_SIZE, &v, sizeof v);
    }
}

#define AT(page) (paged_va + (page) * PAGE_SIZE)

static struct vx_received received(uint64_t va)
{
    struct vx_received r;
    CHECK(space_copy_in(&first->space, &r, va, sizeof r) == VX_OK);
    return r;
}

// The pager takes the next request without waiting; false if there is none.
static bool take(struct vx_received *r)
{
    uint32_t status = CALL(recv, endpoint, OUT(0), 1, 0);
    if (status == VX_WOULD_BLOCK)
        return false;
    CHECK(status == VX_OK);
    *r = received(OUT(0));
    return true;
}

static struct vx_received wanted(uint64_t page)
{
    struct vx_received r = {0};
    CHECK(take(&r));
    CHECK(r.flags == VX_RECEIVED_KERNEL && r.cookie == COOKIE && r.token);
    CHECK(r.msg.tag == VX_TAG_PAGE_WANTED && r.msg.words == 4 && r.msg.word[1] == page &&
          r.msg.word[2] == 1);
    return r;
}

static uint32_t answer(uint64_t token, uint64_t tag)
{
    struct vx_msg m = {.tag = tag};
    poke(IN(1), &m, sizeof m);
    return CALL(reply, token, IN(1));
}

static uint32_t supply(uint64_t page, uint64_t pages)
{
    return CALL(mem_supply, paged, page * PAGE_SIZE, source, page * PAGE_SIZE, pages);
}

static uint64_t bitmap(uint64_t page, uint64_t pages)
{
    CHECK(CALL(mem_dirty, paged, page * PAGE_SIZE, pages, OUT(2)) == VX_OK && RESULT == pages);
    return peek(OUT(2));
}

// A new thread that faults on a page and sleeps.
static struct thread *fault_on(uint64_t page, unsigned access)
{
    struct thread *t = enter();
    CHECK(space_fault(&first->space, AT(page), access) == FAULT_BLOCKED);
    leave(t);
    return t;
}

static enum fault_result refault(struct thread *t, uint64_t page, unsigned access)
{
    CHECK(!blocked(t));
    run(t);
    return space_fault(&first->space, AT(page), access);
}

// What the table says: a TLB may hold the older, read-only entry, whose fault
// flushes it.
static bool table_writable(uint64_t va)
{
    uint64_t pa;
    unsigned access;
    return pt_walk(&first->space.pt, va, &pa, &access) && access & PT_WRITE;
}

// ---- tests ----

static void test_create(void)
{
    boot();
    CHECK(CALL(info, paged) == VX_OK);
    CHECK(sched_current()->regs.r[9] & VX_R_MANAGE);
    CHECK(CALL(mem_create, 0, 0, 4, VX_MEM_PAGED) == VX_INVALID);
    CHECK(CALL(mem_create, endpoint, 0, 4, 0) == VX_INVALID);
    CHECK(CALL(mem_create, endpoint, 0, 4, VX_MEM_PAGED | VX_MEM_EAGER) == VX_INVALID);
    CHECK(CALL(mem_create, endpoint, 0, 4, VX_MEM_PAGED | VX_MEM_UNCACHED) == VX_INVALID);
    CHECK(CALL(mem_create, 999, 0, 4, VX_MEM_PAGED) == VX_BAD_HANDLE);
    CHECK(CALL(mem_create, source, 0, 4, VX_MEM_PAGED) == VX_BAD_HANDLE);
    CHECK(CALL(mem_create, weaker(endpoint, VX_R_ENDPOINT_CALL), 0, 4, VX_MEM_PAGED) ==
          VX_NO_RIGHTS);
    CHECK(CALL(mem_create, endpoint, 0, 0, VX_MEM_PAGED | VX_MEM_RESIZABLE, 8) == VX_OK);
    struct vx_received r;
    CHECK(!take(&r)); // making one asks for nothing
}

static void test_supply_on_fault(void)
{
    boot();
    struct thread *a = fault_on(3, VX_MAP_READ);
    struct thread *b = fault_on(3, VX_MAP_WRITE);
    struct vx_received r = wanted(3);
    CHECK(r.msg.word[0] == a->id && r.msg.word[3] == 0);
    struct vx_received none;
    CHECK(!take(&none)); // one request for the page, whoever waits
    CHECK(supply(3, 1) == VX_OK && RESULT == 1);
    CHECK(!blocked(a) && !blocked(b));
    CHECK(supply(3, 1) == VX_OK && RESULT == 0); // present pages stay
    CHECK(answer(r.token, 0) == VX_OK);          // late, and harmless
    CHECK(refault(a, 3, VX_MAP_READ) == FAULT_DONE);
    CHECK(host_translate(first->space.pt.root, AT(3), PT_READ));
    CHECK(!host_translate(first->space.pt.root, AT(3), PT_WRITE)); // clean: read only
    CHECK(bitmap(3, 1) == 0);
    CHECK(refault(b, 3, VX_MAP_WRITE) == FAULT_DONE);
    CHECK(table_writable(AT(3)));
    finish(a);
    gone(b);
    CHECK(peek(AT(3)) == 1003);
    CHECK(bitmap(3, 1) == 1);
    CHECK(!host_translate(first->space.pt.root, AT(3), PT_WRITE));
    CHECK(bitmap(3, 1) == 0);
    CHECK(space_fault(&first->space, AT(3), VX_MAP_WRITE) == FAULT_DONE);
    CHECK(bitmap(0, 8) == 1u << 3);
    // A protect makes nothing writable that is not marked.
    CHECK(CALL(protect, own_domain, paged_va, PAGES * PAGE_SIZE, VX_MAP_READ) == VX_OK);
    CHECK(CALL(protect, own_domain, paged_va, PAGES * PAGE_SIZE, RW) == VX_OK);
    CHECK(!host_translate(first->space.pt.root, AT(3), PT_WRITE));
}

static void test_verdicts(void)
{
    boot();
    struct thread *a = fault_on(1, VX_MAP_READ);
    struct vx_received r = wanted(1);
    CHECK(answer(r.token, 2) == VX_INVALID); // the token stays
    CHECK(answer(r.token, 0) == VX_OK);      // retry with nothing there: asked again
    CHECK(refault(a, 1, VX_MAP_READ) == FAULT_BLOCKED);
    leave(a);
    r = wanted(1);
    CHECK(answer(r.token, 1) == VX_OK);
    CHECK(refault(a, 1, VX_MAP_READ) == FAULT_PAGER);
    CHECK(space_fault(&first->space, AT(1), VX_MAP_WRITE) == FAULT_PAGER); // it stays
    gone(a);
    struct vx_received none;
    CHECK(!take(&none));
    CHECK(supply(1, 1) == VX_OK && RESULT == 1); // over a failed page
    CHECK(peek(AT(1)) == 1001);

    // A token closed unanswered fails the page.
    a = fault_on(2, VX_MAP_READ);
    r = wanted(2);
    CHECK(CALL(close, r.token) == VX_OK);
    CHECK(refault(a, 2, VX_MAP_READ) == FAULT_PAGER);
    gone(a);
    // An evict forgets it.
    CHECK(CALL(mem_evict, paged, 2 * PAGE_SIZE, 1) == VX_OK && RESULT == 0);
    CHECK(slot_of(paged, 2) == 0);
}

static void test_fail(void)
{
    boot();
    CHECK(supply(0, 2) == VX_OK && RESULT == 2);
    struct thread *a = fault_on(5, VX_MAP_READ);
    CHECK(CALL(mem_fail, paged, 0, 8) == VX_OK);
    CHECK(refault(a, 5, VX_MAP_READ) == FAULT_PAGER);
    CHECK(space_fault(&first->space, AT(0), VX_MAP_READ) == FAULT_DONE); // present
    gone(a);
    struct vx_received none;
    CHECK(!take(&none)); // withdrawn before it was taken
}

static void test_pager_ends(void)
{
    boot();
    struct thread *a = fault_on(7, VX_MAP_READ);
    struct thread *b = fault_on(8, VX_MAP_READ);
    struct vx_received r = wanted(7);
    CHECK(CALL(close, r.token) == VX_OK);
    CHECK(CALL(close, endpoint) == VX_OK);
    settle();
    CHECK(refault(a, 7, VX_MAP_READ) == FAULT_PAGER);
    CHECK(refault(b, 8, VX_MAP_READ) == FAULT_PAGER);
    CHECK(space_fault(&first->space, AT(9), VX_MAP_READ) == FAULT_PAGER); // a later hole
    uint64_t v;
    CHECK(space_copy_in(&first->space, &v, AT(10), sizeof v) == VX_INVALID);
}

// A thread that dies asleep takes its request back.
static void test_withdrawn(void)
{
    boot();
    struct thread *a = fault_on(1, VX_MAP_READ);
    thread_kill(a);
    CHECK(atomic_load(&a->state) == THREAD_EXITED);
    struct vx_received r;
    CHECK(!take(&r)); // never seen
    CHECK(slot_of(paged, 1) == 0);
    object_drop(&a->object);

    a = fault_on(1, VX_MAP_READ);
    struct thread *b = fault_on(1, VX_MAP_READ);
    r = wanted(1);
    uint64_t token = r.token;
    thread_kill(a);
    CHECK(!take(&r)); // another still waits
    thread_kill(b);
    CHECK(take(&r) && r.msg.tag == VX_TAG_CALL_GONE && r.msg.word[0] == token);
    CHECK(answer(token, 0) == VX_REVOKED);
    object_drop(&a->object);
    object_drop(&b->object);
}

static void test_resize(void)
{
    boot();
    CHECK(CALL(mem_create, endpoint, COOKIE, 8, VX_MEM_PAGED | VX_MEM_RESIZABLE, 64) == VX_OK);
    uint64_t m = RESULT, va = map_own(m, 64, RW);
    struct thread *a = enter();
    CHECK(space_fault(&first->space, va + 6 * PAGE_SIZE, VX_MAP_READ) == FAULT_BLOCKED);
    leave(a);
    struct vx_received r = wanted(6);
    uint64_t token = r.token;
    CHECK(CALL(mem_resize, m, 4) == VX_OK && RESULT == 8);
    CHECK(!blocked(a));
    run(a);
    CHECK(space_fault(&first->space, va + 6 * PAGE_SIZE, VX_MAP_READ) == FAULT_BUS);
    gone(a);
    CHECK(take(&r) && r.msg.tag == VX_TAG_CALL_GONE && r.msg.word[0] == token);
    CHECK(CALL(mem_resize, m, 16) == VX_OK && RESULT == 4);
    a = enter();
    CHECK(space_fault(&first->space, va + 6 * PAGE_SIZE, VX_MAP_READ) == FAULT_BLOCKED);
    leave(a);
    wanted(6);
    gone(a);
}

static void test_statuses(void)
{
    boot();
    uint64_t no_manage = weaker(paged, VX_R_MEMORY_MAP_READ);
    uint64_t no_read = weaker(source, VX_R_MEMORY_MAP_WRITE);
    CHECK(CALL(mem_supply, 999, 0, source, 0, 1) == VX_BAD_HANDLE);
    CHECK(CALL(mem_supply, paged, 0, 999, 0, 1) == VX_BAD_HANDLE);
    CHECK(CALL(mem_supply, own_domain, 0, source, 0, 1) == VX_BAD_HANDLE);
    CHECK(CALL(mem_supply, no_manage, 0, source, 0, 1) == VX_NO_RIGHTS);
    CHECK(CALL(mem_supply, paged, 0, no_read, 0, 1) == VX_NO_RIGHTS);
    CHECK(CALL(mem_supply, paged, 1, source, 0, 1) == VX_INVALID);
    CHECK(CALL(mem_supply, paged, 0, source, 1, 1) == VX_INVALID);
    CHECK(CALL(mem_supply, paged, 0, source, 0, 0) == VX_INVALID);
    CHECK(CALL(mem_supply, paged, 0, source, 0, 513) == VX_LIMIT);
    CHECK(CALL(mem_supply, paged, (PAGES - 1) * PAGE_SIZE, source, 0, 2) == VX_INVALID);
    CHECK(CALL(mem_supply, paged, 0, source, (PAGES - 1) * PAGE_SIZE, 2) == VX_INVALID);
    CHECK(CALL(mem_dirty, 999, 0, 1, OUT(2)) == VX_BAD_HANDLE);
    CHECK(CALL(mem_dirty, no_manage, 0, 1, OUT(2)) == VX_NO_RIGHTS);
    CHECK(CALL(mem_dirty, paged, 0, 0, OUT(2)) == VX_INVALID);
    CHECK(CALL(mem_dirty, paged, 0, 513, OUT(2)) == VX_LIMIT);
    CHECK(CALL(mem_dirty, paged, 0, 1, OUT(2) + 4) == VX_INVALID);
    CHECK(CALL(mem_dirty, paged, 0, 1, 0x1000) == VX_INVALID);
    CHECK(CALL(mem_dirty, paged, PAGES * PAGE_SIZE, 1, OUT(2)) == VX_INVALID);
    CHECK(CALL(mem_evict, 999, 0, 1) == VX_BAD_HANDLE);
    CHECK(CALL(mem_evict, no_manage, 0, 1) == VX_NO_RIGHTS);
    CHECK(CALL(mem_evict, paged, 5, 1) == VX_INVALID);
    CHECK(CALL(mem_evict, paged, 0, 513) == VX_LIMIT);
    CHECK(CALL(mem_evict, paged, 0, PAGES + 1) == VX_INVALID);
    CHECK(CALL(mem_fail, 999, 0, 1) == VX_BAD_HANDLE);
    CHECK(CALL(mem_fail, no_manage, 0, 1) == VX_NO_RIGHTS);
    CHECK(CALL(mem_fail, paged, 0, 0) == VX_INVALID);
    CHECK(CALL(mem_fail, paged, 0, 513) == VX_LIMIT);
    CHECK(CALL(mem_fail, paged, PAGES * PAGE_SIZE, 1) == VX_INVALID);
    CHECK(CALL(mem_create, 0, 0, 1, VX_MEM_UNCACHED) == VX_OK);
    CHECK(CALL(mem_supply, paged, 0, RESULT, 0, 1) == VX_INVALID);
    // The source may be the memory itself; a hole in a paged one is zeroes.
    CHECK(CALL(mem_supply, paged, 0, source, 0, 1) == VX_OK && RESULT == 1);
    CHECK(CALL(mem_supply, paged, PAGE_SIZE, paged, 0, 1) == VX_OK && RESULT == 1);
    CHECK(peek(AT(1)) == 1000);
    CHECK(CALL(mem_supply, paged, 2 * PAGE_SIZE, paged, 100 * PAGE_SIZE, 1) == VX_OK);
    CHECK(peek(AT(2)) == 0);
    // None of them left the memory claimed.
    CHECK(!memory_of(paged)->operation);

    // A memory whose maker has little: supply and fail stop at its budget.
    struct domain *d;
    CHECK(domain_new(first, 0, 5, 16 * PAGE_SIZE, &d) == VX_OK);
    struct memory *m;
    CHECK(memory_new(d->account, PAGES, VX_MEM_PAGED, 0, &m) == VX_OK);
    m->pager = object_weak(object_of(endpoint));
    uint64_t h;
    CHECK(handle_install(&first->handles, &m->object, VX_R_MANAGE | VX_R_MEMORY_MAP_READ, &h) ==
          VX_OK);
    CHECK(CALL(mem_supply, h, 0, source, 0, 32) == VX_BUDGET);
    CHECK(!memory_of(h)->operation);
    CHECK(account_charge(d->account, account_limit(d->account) - account_used(d->account)) ==
          VX_OK);
    CHECK(CALL(mem_fail, h, 0, 1) == VX_OK); // its nodes are made already
    CHECK(CALL(mem_supply, h, 100 * PAGE_SIZE, source, 0, 1) == VX_BUDGET);
    // A request nobody can pay for is the faulter's out of memory.
    uint64_t va = map_own(h, PAGES, VX_MAP_READ);
    CHECK(space_fault(&first->space, va + 150 * PAGE_SIZE, VX_MAP_READ) == FAULT_NO_MEMORY);
    uint64_t v;
    CHECK(space_copy_in(&first->space, &v, va + 150 * PAGE_SIZE, sizeof v) == VX_BUDGET);
}

static void test_evict(void)
{
    boot();
    CHECK(supply(0, 150) == VX_OK && RESULT == 150);
    for (uint64_t i = 0; i < 150; i++)
        CHECK(peek(AT(i)) == 1000 + i);
    CHECK(space_fault(&first->space, AT(0), VX_MAP_READ) == FAULT_DONE);
    CHECK(space_fault(&first->space, AT(70), VX_MAP_WRITE) == FAULT_DONE); // dirty
    struct user_pins pins;
    CHECK(space_pin(&first->space, AT(71), 8, &pins) == VX_OK); // dirty and pinned
    CHECK(host_translate(first->space.pt.root, AT(0), PT_READ));
    uint64_t used = account_used(first->account);
    CHECK(CALL(mem_evict, paged, 0, 150) == VX_OK && RESULT == 148);
    CHECK(used - account_used(first->account) == 148 * PAGE_SIZE);
    CHECK(!host_translate(first->space.pt.root, AT(0), PT_READ) && host_tlb_sound());
    CHECK(slot_of(paged, 70) & SLOT_PRESENT && slot_of(paged, 71) & SLOT_PRESENT);
    CHECK(!(slot_of(paged, 70) & SLOT_BUSY) && !slot_of(paged, 1));
    // A pinned page is reported dirty, and stays so.
    CHECK(bitmap(64, 8) == (1u << 6 | 1u << 7));
    CHECK(bitmap(64, 8) == 1u << 7);
    space_unpin(&pins);
    CHECK(bitmap(64, 8) == 1u << 7);
    CHECK(bitmap(64, 8) == 0);
}

// An evict part done: its pages are busy, and whoever meets one sleeps and
// lends the evicter its priority (M01-3 §7: one core, high against low).
static void test_busy(void)
{
    boot();
    CHECK(supply(0, 100) == VX_OK);
    struct thread *low = enter_at(first, LOW + 0);
    SET(mem_evict, paged, 0, 100);
    CHECK(step()); // chosen: busy
    CHECK(slot_of(paged, 9) & SLOT_BUSY);

    struct thread *high = enter();
    CHECK(space_fault(&first->space, AT(9), VX_MAP_READ) == FAULT_BLOCKED);
    CHECK(atomic_load(&low->priority) == HIGH);
    leave(high);
    run(low);
    CHECK(again() == VX_OK && RESULT == 100);
    CHECK(atomic_load(&low->priority) == LOW && !blocked(high));
    // It runs again and finds a hole.
    CHECK(refault(high, 9, VX_MAP_READ) == FAULT_BLOCKED);
    leave(high);
    run(boss);
    wanted(9);
    finish(low);
    gone(high);
}

// The same for the operator: a second operation waits, a resize of a memory
// being supplied is refused, a dirty's pages cannot be written meanwhile.
static void test_operator(void)
{
    boot();
    CHECK(CALL(mem_create, endpoint, COOKIE, 100, VX_MEM_PAGED | VX_MEM_RESIZABLE, 100) == VX_OK);
    uint64_t m = RESULT, va = map_own(m, 100, RW);
    struct thread *a = enter_at(first, LOW);
    SET(mem_supply, m, 0, source, 0, 100);
    CHECK(step()); // some pages in
    struct thread *b = enter();
    CHECK(CALL(mem_resize, m, 4) == VX_BUSY);
    CHECK(CALL(mem_evict, m, 0, 1) == WAIT_BLOCKED);
    CHECK(atomic_load(&a->priority) == HIGH);
    leave(b);
    run(a);
    CHECK(again() == VX_OK && RESULT == 100);
    CHECK(!blocked(b));
    run(b);
    CHECK(again() == VX_OK && RESULT == 1);
    gone(b);

    // A write fault while a dirty has the page busy waits, so that the mark it
    // makes afterwards is not lost. Through a mapping with no entry yet: one
    // already writable is still the walk's to protect.
    uint64_t other = map_own(m, 100, RW);
    CHECK(space_fault(&first->space, va + PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    run(a);
    SET(mem_dirty, m, 0, 8, OUT(2));
    CHECK(step()); // chosen: busy
    b = enter();
    CHECK(space_fault(&first->space, other + PAGE_SIZE, VX_MAP_WRITE) == FAULT_BLOCKED);
    leave(b);
    run(a);
    CHECK(again() == VX_OK);
    CHECK(peek(OUT(2)) == 2);
    CHECK(!blocked(b));
    run(b);
    CHECK(space_fault(&first->space, other + PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    CHECK(CALL(mem_dirty, m, 0, 8, OUT(2)) == VX_OK && peek(OUT(2)) == 2);
    gone(b);

    // A second resize waits for the first, where M1 answered BUSY.
    run(a);
    SET(mem_resize, m, 3);
    CHECK(step());
    b = enter();
    CHECK(CALL(mem_resize, m, 50) == WAIT_BLOCKED);
    leave(b);
    run(a);
    CHECK(again() == VX_OK);
    CHECK(!blocked(b));
    run(b);
    CHECK(again() == VX_OK && RESULT == 3);
    finish(a);
    gone(b);
}

// A thread killed part way leaves no page busy, no claim and no cursor.
static void test_killed_operator(void)
{
    static const uint64_t numbers[] = {VX_OP_mem_evict, VX_OP_mem_dirty, VX_OP_mem_supply};
    for (unsigned k = 0; k < 3; k++) {
        for (unsigned steps = 1; steps <= 2; steps++) {
            boot();
            CHECK(supply(0, 100) == VX_OK);
            for (uint64_t i = 0; numbers[k] == VX_OP_mem_dirty && i < 100; i++)
                CHECK(space_fault(&first->space, AT(i), VX_MAP_WRITE) == FAULT_DONE);
            struct thread *a = enter_at(first, LOW);
            if (numbers[k] == VX_OP_mem_supply)
                SET(mem_supply, paged, 100 * PAGE_SIZE, source, 0, 100);
            else
                set(numbers[k], paged, 0, 100, OUT(2), 0, 0);
            for (unsigned i = 0; i < steps; i++)
                CHECK(step());
            struct thread *b = enter();
            CHECK(CALL(mem_fail, paged, 150 * PAGE_SIZE, 1) == WAIT_BLOCKED);
            leave(b);
            thread_kill(a);
            sched_next();
            settle();
            CHECK(!blocked(b));
            run(b);
            CHECK(again() == VX_OK);
            CHECK(!memory_of(paged)->operation);
            CHECK(list_empty(&memory_of(paged)->waiters));
            for (uint64_t i = 0; i < 100; i++)
                CHECK(!(slot_of(paged, i) & SLOT_BUSY));
            gone(b);
            CHECK(CALL(mem_evict, paged, 0, 100) == VX_OK);
            object_drop(&a->object);
        }
    }
}

// Many waiters are woken a step at a time.
static void test_many_waiters(void)
{
    boot();
    static struct thread *t[80];
    for (int i = 0; i < 80; i++)
        t[i] = fault_on(4, VX_MAP_READ);
    CHECK(supply(4, 1) == VX_OK);
    settle();
    for (int i = 0; i < 80; i++) {
        CHECK(!blocked(t[i]));
        thread_kill(t[i]);
        object_drop(&t[i]->object);
    }
}

static uint64_t word_message(void)
{
    struct vx_msg m = {.tag = 7, .words = 1, .word = {42}};
    poke(IN(3), &m, sizeof m);
    return IN(3);
}

// An output in a paged hole is asked for before anything is consumed.
static void test_outputs(void)
{
    boot();
    CHECK(CALL(endpoint_create, 0) == VX_OK);
    uint64_t service = RESULT;
    uint64_t in = word_message();
    CHECK(CALL(call_start, service, in, 0) == VX_OK);
    uint64_t pending = RESULT;

    // recv: the message stays queued while the page is wanted.
    struct thread *a = enter();
    CHECK(CALL(recv, service, AT(20), 0, 0) == WAIT_BLOCKED);
    leave(a);
    wanted(20);
    struct thread *b = enter();
    CHECK(CALL(recv, service, OUT(4), 1, 0) == VX_OK); // still there for another
    uint64_t token = received(OUT(4)).token;
    CHECK(CALL(reply, token, word_message()) == VX_OK);
    gone(b);
    CHECK(supply(20, 1) == VX_OK);
    CHECK(CALL(call_start, service, word_message(), 0) == VX_OK);
    run(a);
    CHECK(again() == VX_OK);
    CHECK(received(AT(20)).msg.word[0] == 42);
    CHECK(slot_of(paged, 20) & SLOT_DIRTY); // the kernel wrote it
    gone(a);

    // call_result keeps the reply.
    a = enter();
    CHECK(CALL(call_result, pending, AT(21)) == WAIT_BLOCKED);
    leave(a);
    wanted(21);
    CHECK(supply(21, 1) == VX_OK);
    run(a);
    CHECK(again() == VX_OK);
    gone(a);

    // A sync call: the reply's page goes while the caller waits, and is asked
    // for again before the reply is collected.
    CHECK(supply(22, 1) == VX_OK);
    while (CALL(recv, service, OUT(4), 1, 0) == VX_OK)
        CHECK(CALL(reply, received(OUT(4)).token, word_message()) == VX_OK);
    a = enter();
    CHECK(CALL(call, service, word_message(), AT(22), 0, 0) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(recv, service, OUT(4), 1, 0) == VX_OK);
    token = received(OUT(4)).token;
    CHECK(CALL(mem_evict, paged, 22 * PAGE_SIZE, 1) == VX_OK && RESULT == 1);
    CHECK(CALL(reply, token, word_message()) == VX_OK);
    run(a);
    CHECK(again() == WAIT_BLOCKED);
    leave(a);
    wanted(22);
    CHECK(supply(22, 1) == VX_OK);
    run(a);
    CHECK(again() == VX_OK);
    gone(a);

    // waitset_wait, mem_dirty's bitmap, a copy in and an address wait.
    CHECK(CALL(signal_create, 0) == VX_OK);
    uint64_t signal = RESULT;
    CHECK(CALL(waitset_create, 0) == VX_OK);
    uint64_t set_handle = RESULT;
    CHECK(CALL(waitset_watch, set_handle, signal, 1, 9) == VX_OK);
    CHECK(CALL(signal_raise, signal, 1) == VX_OK);
    a = enter();
    CHECK(CALL(waitset_wait, set_handle, AT(30), 1, 0, 0) == WAIT_BLOCKED);
    leave(a);
    wanted(30);
    CHECK(supply(30, 1) == VX_OK);
    run(a);
    CHECK(again() == VX_OK && RESULT == 1);
    CHECK(peek(AT(30)) == 9);
    gone(a);

    a = enter();
    CHECK(CALL(mem_dirty, paged, 0, 8, AT(31)) == WAIT_BLOCKED);
    leave(a);
    wanted(31);
    CHECK(supply(31, 1) == VX_OK); // the memory was not claimed
    run(a);
    CHECK(again() == VX_OK);
    gone(a);

    a = enter();
    CHECK(CALL(log_write, 0, AT(32), 4) == WAIT_BLOCKED);
    leave(a);
    wanted(32);
    CHECK(supply(32, 1) == VX_OK);
    run(a);
    CHECK(again() == VX_OK);
    gone(a);

    a = enter();
    CHECK(CALL(addr_wait, AT(33), 1, 0, 0, 0) == WAIT_BLOCKED);
    leave(a);
    wanted(33);
    CHECK(supply(33, 1) == VX_OK);
    run(a);
    CHECK(again() == VX_WOULD_BLOCK); // the word is not 1
    gone(a);

    // A failed page makes the buffer invalid, and recv takes nothing.
    CHECK(CALL(mem_fail, paged, 40 * PAGE_SIZE, 1) == VX_OK);
    CHECK(CALL(call_start, service, word_message(), 0) == VX_OK);
    CHECK(CALL(recv, service, AT(40), 1, 0) == VX_INVALID);
    CHECK(CALL(recv, service, OUT(4), 1, 0) == VX_OK);
}

static void test_reclaimed(void)
{
    boot();
    uint64_t used = account_used(first->account);
    CHECK(CALL(mem_create, endpoint, COOKIE, 8, VX_MEM_PAGED) == VX_OK);
    uint64_t m = RESULT, va = map_own(m, 8, RW);
    struct thread *a = enter();
    CHECK(space_fault(&first->space, va, VX_MAP_READ) == FAULT_BLOCKED);
    leave(a);
    // Unmapped and closed with a thread asleep: it is woken to find that out.
    CHECK(CALL(unmap, own_domain, va, 8 * PAGE_SIZE) == VX_OK);
    CHECK(CALL(close, m) == VX_OK);
    settle();
    CHECK(!blocked(a));
    run(a);
    CHECK(space_fault(&first->space, va, VX_MAP_READ) == FAULT_UNMAPPED);
    gone(a);
    struct vx_received r;
    while (take(&r))
        CHECK(!r.token || CALL(close, r.token) == VX_OK);
    settle();
    // Page tables and the threads' slabs stay.
    CHECK(account_used(first->account) <= used + 8 * PAGE_SIZE);
}

int main(void)
{
    test_create();
    test_supply_on_fault();
    test_verdicts();
    test_fail();
    test_pager_ends();
    test_withdrawn();
    test_resize();
    test_statuses();
    test_evict();
    test_busy();
    test_operator();
    test_killed_operator();
    test_many_waiters();
    test_outputs();
    test_reclaimed();
    return TEST_RESULT();
}
