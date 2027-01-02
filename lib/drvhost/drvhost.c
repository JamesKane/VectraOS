// SPDX-License-Identifier: BSD-2-Clause
#include <drvhost/drvhost.h>
#include <rt/string.h>
#include <urt/startup.h>

static struct {
    const struct driver *driver;
    struct drv drv;
    struct dispatcher loop;
    struct nodetree *tree;
    struct nodeserve serve;
    int kick[PORT_CLIENTS];
    struct dispatch_timer overdue;
} host;

static void expired(struct dispatch_timer *t);

static void arm(void)
{
    uint64_t at = host.driver->deadline ? host.driver->deadline() : 0;
    if (!at)
        dispatch_timer_cancel(&host.loop, &host.overdue);
    else if (!host.overdue.armed || host.overdue.deadline != at)
        dispatch_timer_arm(&host.loop, &host.overdue, at, 0, expired);
}

static void expired(struct dispatch_timer *t)
{
    (void)t;
    host.driver->expired();
    arm();
}

static void interrupted(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    host.driver->interrupted();
    arm();
}

static void kicked(void *ctx, uint64_t bits)
{
    (void)bits;
    port_poll(host.driver->port, (unsigned)(uintptr_t)ctx);
    arm();
}

// Level-watched: port_poll takes the bits.
static void watch(void *ctx, unsigned client, struct handle kick)
{
    (void)ctx;
    host.kick[client] =
        dispatch_add(&host.loop, kick, PORT_DONE, kicked, (void *)(uintptr_t)client);
}

static void unwatch(void *ctx, unsigned client)
{
    (void)ctx;
    if (host.kick[client] >= 0)
        dispatch_remove(&host.loop, host.kick[client]);
}

// What devmgr asks: to answer, to stop, and in a debug build to fall silent.
static void asked(void *ctx, uint64_t bits)
{
    (void)ctx;
#if VX_DEBUG
    // Said once done: a test waits for it before it relies on it.
    if (bits & DRV_STALL && host.driver->stall) {
        host.driver->stall();
        vx_print("%s: told to stall", host.driver->name);
    }
    if (bits & DRV_STRAY && host.driver->stray) {
        host.driver->stray();
        vx_print("%s: told to stray", host.driver->name);
    }
    if (bits & DRV_HANG) {
        struct handle never = {};
        uint64_t seen;
        if (vx_signal_create(&never) == VX_OK)
            (void)vx_signal_wait(never, 1, UINT64_MAX, 0, &seen);
    }
#endif
    // A driver that says nothing is taken to be running (§3.7).
#if VX_DEBUG
    static bool refusing;
    refusing = refusing || bits & DRV_REFUSE;
    if (refusing)
        bits &= ~DRV_QUIESCE;
#endif
    if (bits & DRV_QUIESCE && host.driver->quiesce && host.driver->quiesce())
        (void)vx_signal_raise(host.drv.ready, DRV_STOPPED);
    if (bits & DRV_PING)
        (void)vx_signal_raise(host.drv.ready, DRV_PONG);
}

[[noreturn]] static void cannot(const char *why, uint64_t code)
{
    vx_print("%s: %s", host.driver->name, why);
    vx_exits(code, why);
}

static uint64_t clock_now(void *ctx)
{
    (void)ctx;
    return drv_now();
}

void drv_say_faults(const char *name, const struct vx_stream_fault *fault, uint64_t count)
{
    for (uint64_t i = 0; i < count; i++)
        vx_print("%s: DMA refused: %s at %llx, %llu times", name,
                 fault[i].direction & VX_MAP_WRITE ? "write" : "read",
                 (unsigned long long)fault[i].address, (unsigned long long)fault[i].count);
}

struct dispatcher *drv_begin(const struct driver *driver)
{
    memset(&host, 0, sizeof host);
    host.driver = driver;
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    if (dispatch_init(&host.loop, &(struct dispatch_config){.now = clock_now}) != VX_OK)
        cannot("no dispatcher", 1);
    if (!drv_start(&host.drv))
        cannot("the grant is not whole", DRV_EXIT_CANNOT);
#if VX_DEBUG
    vx_print("vx-check: driver.confined %s", drv_confined(&host.drv) ? "pass" : "fail");
#endif
    const char *why = driver->probe(&host.drv);
    if (why)
        cannot(why, host.drv.retry ? 1 : DRV_EXIT_CANNOT);
    host.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!endpoint.value || !host.tree ||
        !nodetree_add_text(nodetree_root(host.tree), "status", driver->status, nullptr, nullptr) ||
        nodeserve_start(&host.serve, &(struct nodeserve_config){.self = vx_self(),
                                                                .endpoint = endpoint,
                                                                .tree = host.tree,
                                                                .dispatcher = &host.loop}) != VX_OK)
        cannot("cannot serve", 1);
    port_server_init(driver->port, vx_self(), host.drv.port, driver->host);
    driver->port->watch = watch;
    driver->port->unwatch = unwatch;
    if (dispatch_server(&host.loop, &driver->port->carriage) < 0 ||
        dispatch_add(&host.loop, host.drv.line, 1, interrupted, nullptr) < 0 ||
        dispatch_signal(&host.loop, host.drv.ping,
                        DRV_PING | DRV_QUIESCE | DRV_HANG | DRV_STALL | DRV_STRAY | DRV_REFUSE,
                        asked, nullptr) < 0)
        cannot("cannot serve its class", 1);
    // A DMA the unit stops may have no interrupt after it: it is told too.
    struct handle fault = {};
    if (vx_signal_create(&fault) != VX_OK || vx_stream_notify(host.drv.stream, fault, 1) != VX_OK ||
        dispatch_signal(&host.loop, fault, 1, interrupted, nullptr) < 0)
        cannot("cannot hear of a fault", 1);
    (void)vx_signal_raise(host.drv.ready, DRV_READY);
    return &host.loop;
}

[[noreturn]] void drv_run(const struct driver *driver)
{
    dispatch_run(drv_begin(driver));
    cannot("the loop ended", 1);
}
