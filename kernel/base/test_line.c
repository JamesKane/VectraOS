// SPDX-License-Identifier: BSD-2-Clause
// Lines through the system calls against the host machine (kernel §3.7): who may
// take one, masking and acknowledgement, sharing, and what severing does.
#include <kbase/debug.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/lease.h>
#include <kbase/line.h>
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
    lease_reset();
    line_reset();
    memset(host_lines, 0, sizeof host_lines);
    memset(host_msi, 0, sizeof host_msi);
    host_msi_slots = MSI_SLOTS;
    bindings_reset();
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

#define EVENTS OUT(2)
#define LEVEL VX_LINE_LEVEL
#define SHARED VX_LINE_SHARED

static uint64_t top, set;

static void start(void)
{
    boot(2);
    CHECK(CALL(lease_root, 0) == VX_OK);
    top = RESULT;
    CHECK(CALL(waitset_create, 0) == VX_OK);
    set = RESULT;
}

static uint64_t lease_of_line(uint32_t number)
{
    struct vx_lease_spec spec = {.lines = OUT(1), .line_count = 1};
    CHECK(space_copy_out(&first->space, OUT(1), &number, sizeof number) == VX_OK);
    CHECK(space_copy_out(&first->space, OUT(0), &spec, sizeof spec) == VX_OK);
    CHECK(CALL(lease_derive, top, OUT(0)) == VX_OK);
    return RESULT;
}

static uint64_t line(uint64_t from, uint32_t number, unsigned flags)
{
    CHECK(CALL(line_wired, from, number, flags) == VX_OK);
    return RESULT;
}

static void watch(uint64_t l, uint64_t cookie)
{
    CHECK(CALL(waitset_watch, set, l, 1, cookie) == VX_OK);
}

// The events waiting, one bit per cookie; a gone source's cookie is in *gone.
static uint64_t events(uint64_t *gone)
{
    uint64_t seen = 0, out[8 * 4];
    if (gone)
        *gone = 0;
    uint32_t status = CALL(waitset_wait, set, EVENTS, 8, 1);
    if (status == VX_WOULD_BLOCK || status == VX_TIMED_OUT)
        return 0;
    CHECK(status == VX_OK);
    uint64_t n = RESULT;
    CHECK(n <= 8 && space_copy_in(&first->space, out, EVENTS, n * 32) == VX_OK);
    for (uint64_t i = 0; i < n; i++) {
        seen |= UINT64_C(1) << out[4 * i];
        if (gone && out[4 * i + 2] >> 32 & 1)
            *gone |= UINT64_C(1) << out[4 * i];
    }
    return seen;
}

static void test_take(void)
{
    start();
    uint64_t a = lease_of_line(33);
    CHECK(CALL(line_wired, a, 34, LEVEL) == VX_NO_RIGHTS);
    CHECK(CALL(line_wired, a, 33, 8) == VX_INVALID);
    CHECK(CALL(line_wired, top, 5, 0) == VX_INVALID); // no such input
    CHECK(CALL(line_wired, top, UINT64_C(1) << 32 | 33, 0) == VX_INVALID);
    uint64_t n = line(a, 33, LEVEL);
    CHECK(host_lines[33].open && host_lines[33].masked && host_lines[33].flags == LEVEL);
    CHECK(CALL(line_wired, a, 33, LEVEL) == VX_BUSY);
    CHECK(CALL(line_wired, a, 33, LEVEL | SHARED) == VX_BUSY); // the holder did not ask to share

    CHECK(CALL(line_info, n, OUT(0)) == VX_OK);
    struct vx_line_info info;
    CHECK(space_copy_in(&first->space, &info, OUT(0), sizeof info) == VX_OK);
    CHECK(info.kind == 1 && info.count == 1 && info.number_or_flags == 33 &&
          info.core[0] == host_lines[33].core);

    CHECK(CALL(line_steer, n, 1, 0, OUT(0)) == VX_INVALID);
    CHECK(CALL(line_steer, n, 0, 2, OUT(0)) == VX_INVALID);
    host_lines[33].in_service = true;
    CHECK(CALL(line_steer, n, 0, 1, OUT(0)) == VX_BUSY);
    host_lines[33].in_service = false;
    CHECK(CALL(line_steer, n, 0, 1, OUT(0)) == VX_OK);
    struct vx_vector v;
    CHECK(space_copy_in(&first->space, &v, OUT(0), sizeof v) == VX_OK);
    CHECK(v.core == 1 && host_lines[33].core == 1);
    CHECK(CALL(line_ack, weaker(n, VX_R_INSPECT), 1) == VX_NO_RIGHTS);
    CHECK(CALL(line_ack, n, 2) == VX_INVALID);
}

static void test_level(void)
{
    start();
    uint64_t n = line(top, 33, LEVEL);
    watch(n, 1);
    CHECK(events(nullptr) == 0);
    CHECK(CALL(line_ack, n, 1) == VX_OK); // arms it
    CHECK(!host_lines[33].masked);
    line_arrived(33);
    CHECK(host_lines[33].masked);
    CHECK(events(nullptr) == 2);
    CHECK(events(nullptr) == 2); // a level: reporting consumes nothing
    CHECK(CALL(line_ack, n, 0) == VX_OK && host_lines[33].masked);
    CHECK(CALL(line_ack, n, 1) == VX_OK);
    CHECK(!host_lines[33].masked && events(nullptr) == 0);
}

static void test_edge(void)
{
    start();
    uint64_t n = line(top, 34, 0);
    watch(n, 1);
    CHECK(host_lines[34].masked);
    line_arrived(34); // one in flight from before: the arming is still owed
    CHECK(CALL(line_ack, n, 1) == VX_OK);
    line_arrived(34);
    CHECK(!host_lines[34].masked && events(nullptr) == 2); // never masked once armed
    CHECK(CALL(line_ack, n, 1) == VX_OK);
    CHECK(events(nullptr) == 0);
}

static void test_shared(void)
{
    start();
    uint64_t a = line(top, 33, LEVEL | SHARED);
    CHECK(CALL(line_wired, top, 33, SHARED) == VX_BUSY); // another trigger
    CHECK(CALL(line_wired, top, 33, LEVEL) == VX_BUSY);
    CHECK(CALL(line_ack, a, 1) == VX_OK);
    uint64_t b = line(top, 33, LEVEL | SHARED);
    CHECK(!host_lines[33].masked); // joining changes nothing
    watch(a, 1);
    watch(b, 2);
    line_arrived(33);
    CHECK(events(nullptr) == 6 && host_lines[33].masked);
    CHECK(CALL(line_ack, a, 1) == VX_OK);
    CHECK(host_lines[33].masked); // until all have
    CHECK(CALL(line_ack, a, 1) == VX_OK && host_lines[33].masked);
    CHECK(CALL(line_ack, b, 1) == VX_OK && !host_lines[33].masked);

    // A holder that ends counts as acknowledged.
    line_arrived(33);
    CHECK(CALL(line_ack, a, 1) == VX_OK && host_lines[33].masked);
    CHECK(CALL(destroy, b) == VX_OK);
    CHECK(!host_lines[33].masked && host_lines[33].open);
    CHECK(CALL(line_ack, b, 1) == VX_REVOKED);
    close_handle(a); // the last holder: closed at the controller
    CHECK(!host_lines[33].open && host_lines[33].masked);
    line_arrived(33); // late: stays masked
    CHECK(host_lines[33].masked);
}

static void test_severed(void)
{
    start();
    uint64_t a = lease_of_line(33), n = line(a, 33, LEVEL), gone = 0;
    watch(n, 1);
    CHECK(CALL(lease_end, a, 1) == VX_OK);
    // By the time the call answers it is off its wire, and another may take it.
    CHECK(!host_lines[33].open);
    CHECK(CALL(line_ack, n, 1) == VX_REVOKED);
    CHECK(events(&gone) == 2 && gone == 2);
    CHECK(CALL(lease_state, a) == VX_OK && RESULT == 2);
    CHECK(CALL(line_wired, a, 33, LEVEL) == VX_REVOKED);
    line(top, 33, LEVEL);
}

// A lease holding one requester, with vectors to give.
static uint64_t lease_of_messages(uint32_t requester, uint32_t vectors)
{
    struct vx_dma_identity id = {.type = 1, .requester = requester};
    struct vx_lease_spec spec = {.identities = OUT(1), .identity_count = 1, .vectors = vectors};
    CHECK(space_copy_out(&first->space, OUT(1), &id, sizeof id) == VX_OK);
    CHECK(space_copy_out(&first->space, OUT(0), &spec, sizeof spec) == VX_OK);
    CHECK(CALL(lease_derive, top, OUT(0)) == VX_OK);
    return RESULT;
}

static struct vx_vector vector(unsigned i)
{
    struct vx_vector v;
    CHECK(space_copy_in(&first->space, &v, OUT(3) + i * sizeof v, sizeof v) == VX_OK);
    return v;
}

static uint32_t messages(uint64_t lease, uint32_t requester, unsigned msix, unsigned count)
{
    return CALL(line_message, lease, requester, msix, count, OUT(3));
}

static unsigned opened(void)
{
    unsigned n = 0;
    for (unsigned i = 0; i < MSI_SLOTS; i++)
        n += host_msi[i].open;
    return n;
}

static void test_messages(void)
{
    start();
    uint64_t a = lease_of_messages(0x18, 8);
    CHECK(messages(a, 0x19, 1, 1) == VX_NO_RIGHTS);
    CHECK(messages(a, 0x18, 0, 2) == VX_INVALID); // MSI has one
    CHECK(messages(a, 0x18, 1, 0) == VX_INVALID);
    CHECK(messages(a, 0x18, 1, 33) == VX_INVALID);
    CHECK(messages(a, 0x18, 1, 9) == VX_LIMIT); // the budget
    CHECK(messages(a, 0x18, 1, 4) == VX_OK);
    uint64_t n = RESULT;
    CHECK(opened() == 4 && vector(0).data != vector(3).data);
    CHECK(host_msi[vector(1).data].requester == 0x18);
    CHECK(vector(0).core != vector(1).core); // spread
    CHECK(messages(a, 0x18, 1, 5) == VX_LIMIT);

    CHECK(CALL(waitset_watch, set, n, 0xf, 1) == VX_OK);
    CHECK(events(nullptr) == 0);
    line_message_arrived(vector(2).data);
    line_message_arrived(vector(2).data);
    line_message_arrived(200); // nobody's
    CHECK(events(nullptr) == 2);
    CHECK(CALL(line_ack, n, 16) == VX_INVALID);
    CHECK(CALL(line_ack, n, 4) == VX_OK);
    CHECK(events(nullptr) == 0);

    CHECK(CALL(line_info, n, OUT(0)) == VX_OK);
    struct vx_line_info info;
    CHECK(space_copy_in(&first->space, &info, OUT(0), sizeof info) == VX_OK);
    CHECK(info.kind == 2 && info.count == 4 && info.number_or_flags == 0x18);
    CHECK(info.core[1] == host_msi[vector(1).data].core);
    CHECK(CALL(line_steer, n, 4, 0, OUT(0)) == VX_INVALID);
    uint32_t data = vector(1).data;
    CHECK(CALL(line_steer, n, 1, 0, OUT(0)) == VX_OK && host_msi[data].core == 0);

    close_handle(n);
    CHECK(opened() == 0);
    (void)events(nullptr); // the watch of it says it is gone
    line_message_arrived(data);
    // The vectors are the lease's again, and go with it when it ends.
    CHECK(messages(a, 0x18, 1, 8) == VX_OK);
    n = RESULT;
    uint64_t gone = 0;
    CHECK(CALL(waitset_watch, set, n, 0xf, 2) == VX_OK);
    CHECK(CALL(lease_end, a, 1) == VX_OK);
    settle();
    CHECK(opened() == 0 && events(&gone) == 4 && gone == 4);
    CHECK(CALL(line_ack, n, 1) == VX_REVOKED);

    // No way from the requester, and a machine with too few numbers: nothing is
    // kept.
    uint64_t b = lease_of_messages(9u << 16, 8);
    CHECK(messages(b, 9u << 16, 1, 2) == VX_UNSUPPORTED && opened() == 0);
    host_msi_slots = 3;
    uint64_t c = lease_of_messages(0x20, 8);
    CHECK(messages(c, 0x20, 1, 4) == VX_LIMIT);
    settle();
    CHECK(opened() == 0 && messages(c, 0x20, 1, 3) == VX_OK);
    host_msi_slots = 0;
    CHECK(messages(c, 0x20, 1, 1) == VX_UNSUPPORTED);
}

int main(void)
{
    test_messages();
    test_take();
    test_level();
    test_edge();
    test_shared();
    test_severed();
    return TEST_RESULT();
}
