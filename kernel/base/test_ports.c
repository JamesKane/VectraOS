// SPDX-License-Identifier: BSD-2-Clause
// I/O port grants through the system calls against the host machine (kernel
// §3.7): who may give which, and that severing and domain death take them back.
#include <kbase/debug.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/lease.h>
#include <kbase/ports.h>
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

static uint64_t top;

static void start(void)
{
    boot(1);
    CHECK(CALL(lease_root, 0) == VX_OK);
    top = RESULT;
}

static uint64_t lease_of_ports(uint16_t base, uint16_t count)
{
    struct vx_ports range = {.base = base, .count = count};
    struct vx_lease_spec spec = {.ports = OUT(1), .port_count = 1};
    CHECK(space_copy_out(&first->space, OUT(1), &range, sizeof range) == VX_OK);
    CHECK(space_copy_out(&first->space, OUT(0), &spec, sizeof spec) == VX_OK);
    CHECK(CALL(lease_derive, top, OUT(0)) == VX_OK);
    return RESULT;
}

static struct domain *child(uint64_t *handle)
{
    struct domain *d;
    CHECK(domain_new(first, 0, LOW, UINT64_C(1) << 20, &d) == VX_OK);
    CHECK(object_hold(&d->object));
    CHECK(handle_install(&first->handles, &d->object, ALL_DOMAIN, handle) == VX_OK);
    object_drop(&d->object);
    return d;
}

static bool allowed(const struct domain *d, unsigned port)
{
    const struct ioports *io = d->space.io;
    if (!io)
        return false;
    const uint8_t *bits = machine_phys(io->page[port / 8 / PAGE_SIZE]);
    return !(bits[port / 8 % PAGE_SIZE] & 1u << port % 8);
}

static void test_grant(void)
{
    start();
    uint64_t h = 0, a = lease_of_ports(0x1000, 0x20);
    struct domain *d = child(&h);
    CHECK(CALL(ports_grant, a, h, 0x1000, 0) == VX_INVALID);
    CHECK(CALL(ports_grant, a, h, 0xffff, 2) == VX_INVALID);
    CHECK(CALL(ports_grant, a, h, 0x10000, 1) == VX_INVALID);
    CHECK(CALL(ports_grant, a, h, 0xfff, 2) == VX_NO_RIGHTS);
    CHECK(CALL(ports_grant, a, h, 0x1010, 0x11) == VX_NO_RIGHTS);
    CHECK(CALL(ports_grant, top, h, 0x3f8, 8) == VX_NO_RIGHTS); // the kernel's
    CHECK(CALL(ports_grant, weaker(a, VX_R_INSPECT), h, 0x1000, 1) == VX_NO_RIGHTS);
    CHECK(CALL(ports_grant, a, weaker(h, VX_R_INSPECT), 0x1000, 1) == VX_NO_RIGHTS);
    CHECK(!d->space.io);

    CHECK(CALL(ports_grant, a, h, 0x1008, 8) == VX_OK);
    CHECK(!allowed(d, 0x1007) && allowed(d, 0x1008) && allowed(d, 0x100f) && !allowed(d, 0x1010));
    CHECK(CALL(ports_grant, a, h, 0x100f, 1) == VX_BUSY);
    CHECK(CALL(ports_grant, top, h, 0x1000, 9) == VX_BUSY);
    CHECK(CALL(ports_grant, a, h, 0x1000, 8) == VX_OK);
    host_ports = false;
    CHECK(CALL(ports_grant, a, h, 0x1010, 8) == VX_UNSUPPORTED);
    host_ports = true;
}

static void test_severed(void)
{
    start();
    uint64_t h = 0, a = lease_of_ports(0x1000, 0x20), b = lease_of_ports(0x2000, 0x20);
    struct domain *d = child(&h);
    CHECK(CALL(ports_grant, a, h, 0x1000, 8) == VX_OK);
    CHECK(CALL(ports_grant, b, h, 0x2000, 8) == VX_OK);
    uint64_t before = atomic_load(&d->space.io->generation);
    CHECK(CALL(lease_end, a, 1) == VX_OK);
    // By the time the call answers, the ports are gone, on every core.
    CHECK(!allowed(d, 0x1000) && allowed(d, 0x2000));
    CHECK(atomic_load(&d->space.io->generation) != before);
    CHECK(CALL(lease_state, a) == VX_OK && RESULT == 2);
    CHECK(CALL(ports_grant, a, h, 0x1000, 8) == VX_REVOKED);
    close_handle(b); // and closing the lease severs
    for (int i = 0; i < 8; i++)
        settle();
    CHECK(!allowed(d, 0x2000));
}

static void test_domain_dies(void)
{
    start();
    uint64_t h = 0, a = lease_of_ports(0x1000, 0x20);
    child(&h);
    CHECK(CALL(ports_grant, a, h, 0x1000, 8) == VX_OK);
    CHECK(CALL(domain_kill, h, 1) == VX_OK);
    for (int i = 0; i < 8; i++)
        settle();
    CHECK(CALL(ports_grant, a, h, 0x1008, 8) == VX_REVOKED);
    CHECK(CALL(lease_end, a, 1) == VX_OK); // nothing left under it to wait for
    CHECK(CALL(lease_state, a) == VX_OK && RESULT == 2);
}

int main(void)
{
    test_grant();
    test_severed();
    test_domain_dies();
    return TEST_RESULT();
}
