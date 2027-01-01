// SPDX-License-Identifier: BSD-2-Clause
// What a driver's instance stands in, whatever the device: the runtime it calls,
// its grant and an IOMMU stream. The includer defines WORLD_BAR, the grant's
// name of its registers, and holds(): whether its device still has iova.
#pragma once
#include <drvhost/drvhost.h>
#include <rt/format.h>
#include <rt/string.h>
#include <rt/test.h>
#include <setjmp.h>
#include <stdlib.h>
#include <sysfake/fake.h>

#define SECOND UINT64_C(1000000000)
#define MAPPINGS 256

static struct {
    uint64_t now;
    // The grant.
    struct handle self, config, bar, line, stream, port, ready, ping, serves, service, notify;
    uint64_t notify_bits;
    // The stream: what the device may reach. It ends with the instance.
    struct {
        uint64_t iova, bytes;
        uint8_t *at;
        uint32_t direction;
    } map[MAPPINGS];
    uint64_t next_iova;
    bool paged; // a Memory of several pages is attached as a segment for each
    struct vx_stream_fault fault[32];
    unsigned faults;
    // What the driver said, and how it ended.
    char log[4096];
    jmp_buf ended;
    bool may_end;
    uint64_t code;
} w;

// ---- the runtime ----

void vx_print(const char *fmt, ...)
{
    size_t at = strlen(w.log);
    va_list args;
    va_start(args, fmt);
    at += vx_vsnprintf(w.log + at, sizeof w.log - at - 1, fmt, args);
    va_end(args);
    if (at < sizeof w.log - 1)
        memcpy(w.log + at, "\n", 2);
}

void vx_exits(uint64_t code, const char *message)
{
    (void)message;
    CHECK(w.may_end);
    w.code = code;
    longjmp(w.ended, 1);
}

struct handle vx_self(void)
{
    return w.self;
}

struct handle vx_startup_handle(enum vx_startup_type type)
{
    return type == VX_START_EXPORT ? w.serves : (struct handle){};
}

static const struct {
    const char *name;
    const struct handle *handle;
} grant[] = {
    {"mmio config 0 4096", &w.config}, {WORLD_BAR " 0 4096", &w.bar},
    {"irq vec 0 1", &w.line},          {"stream dma 0 0", &w.stream},
    {"port class 0 0", &w.port},       {"ready signal 0 0", &w.ready},
    {"ping signal 0 0", &w.ping},
};

bool vx_startup_entry(unsigned i, struct vx_startup_entry *out)
{
    if (i >= sizeof grant / sizeof *grant)
        return false;
    *out = (struct vx_startup_entry){VX_START_DEVICE, (uint16_t)i, 0, *grant[i].handle};
    return true;
}

const char *vx_startup_name(unsigned i)
{
    return i < sizeof grant / sizeof *grant ? grant[i].name : nullptr;
}

void *vx_alloc(size_t size)
{
    return calloc(1, size);
}

void vx_free(void *p)
{
    free(p);
}

uint64_t drv_now(void)
{
    return w.now;
}

void drv_sleep_us(uint32_t us)
{
    w.now += us * UINT64_C(1000);
}

// ---- the stream ----

// Whether the device may still read or write there.
static bool holds(uint64_t iova, uint64_t bytes);

// The host's view of what a device's access of iova reaches, or null and a fault.
static uint8_t *reach(uint64_t iova, uint64_t bytes, uint32_t direction)
{
    for (unsigned i = 0; i < MAPPINGS; i++)
        if (w.map[i].at && iova >= w.map[i].iova &&
            iova - w.map[i].iova + bytes <= w.map[i].bytes && w.map[i].direction & direction)
            return w.map[i].at + (iova - w.map[i].iova);
    if (w.faults < 32)
        w.fault[w.faults++] = (struct vx_stream_fault){.address = iova, .direction = direction};
    if (w.notify.value)
        (void)vx_signal_raise(w.notify, w.notify_bits);
    return nullptr;
}

// ---- the kernel's part that the fake has not ----

static bool op(enum vx_op op, const uint64_t a[6], struct vx_result *r)
{
    *r = (struct vx_result){};
    if (op == VX_OP_line_ack) {
        uint64_t bits;
        if (a[1] != 1)
            r->status = VX_INVALID; // one vector
        else
            (void)vx_signal_wait(w.line, 1, 1, 0, &bits);
    } else if (op == VX_OP_info && a[0] == w.stream.value) {
        r->r1 = VX_KIND_STREAM;
        r->r3 = 1; // behind a unit
    } else if (op == VX_OP_stream_attach && a[0] == w.stream.value) {
        uint64_t at = 0, bytes = a[3] * VX_PAGE_SIZE;
        unsigned i = 0;
        while (i < MAPPINGS && w.map[i].at)
            i++;
        CHECK(i < MAPPINGS);
        CHECK(vx_map(w.self, (struct handle){a[1]}, a[2], bytes, 0, VX_MAP_READ, &at) == VX_OK);
        w.map[i].iova = w.next_iova;
        w.map[i].bytes = bytes;
        w.map[i].at = (uint8_t *)(uintptr_t)at;
        w.map[i].direction = (uint32_t)a[4];
        w.next_iova += bytes + VX_PAGE_SIZE;
        struct vx_segment *out = (void *)(uintptr_t)a[5];
        uint64_t step = w.paged && a[3] > 1 ? VX_PAGE_SIZE : bytes;
        for (uint64_t off = 0; off < bytes; off += step)
            out[r->r1++] = (struct vx_segment){w.map[i].iova + off, step};
    } else if (op == VX_OP_stream_detach && a[0] == w.stream.value) {
        // Nothing is taken back from a device that may still write it (I3).
        CHECK(!holds(a[1], a[2] * VX_PAGE_SIZE));
        for (unsigned i = 0; i < MAPPINGS; i++)
            if (w.map[i].iova == a[1])
                w.map[i].at = nullptr;
    } else if (op == VX_OP_stream_faults && a[0] == w.stream.value) {
        unsigned n = w.faults < a[2] ? w.faults : (unsigned)a[2];
        memcpy((void *)(uintptr_t)a[1], w.fault, n * sizeof *w.fault);
        memmove(w.fault, w.fault + n, (w.faults - n) * sizeof *w.fault);
        w.faults -= n;
        r->r1 = n;
    } else if (op == VX_OP_stream_notify && a[0] == w.stream.value) {
        w.notify = (struct handle){a[1]};
        w.notify_bits = a[2];
    } else {
        return false;
    }
    return true;
}

// ---- the world ----

static struct port client;
static struct dispatcher *loop;

[[maybe_unused]] static uint64_t world_clock(void *ctx)
{
    (void)ctx;
    return w.now;
}

static void run(void)
{
    for (unsigned i = 0; i < 100 && dispatch_step(loop, 1) == VX_OK; i++) {
    }
}

static void served(void *, struct handle)
{
    run();
}

// A new instance's grant: new handles, a new stream, the same device. What the
// last instance had attached is detached, as the kernel does when it ends.
static void instance(void)
{
    vx_fake_reset();
    session_handler_depth = 0; // an instance that ended was inside a handler
    uint64_t now = w.now;
    memset(&w, 0, sizeof w);
    w.now = now + SECOND;
    w.next_iova = 0x100000;
    w.self = (struct handle){1}; // the fake maps into its one address space
    CHECK(vx_mem_create(1, VX_MEM_EAGER, 0, &w.config) == VX_OK);
    CHECK(vx_attenuate(w.config, VX_R_INSPECT | VX_R_MEMORY_MAP_READ) == VX_OK);
    CHECK(vx_mem_create(1, VX_MEM_EAGER, 0, &w.bar) == VX_OK);
    CHECK(vx_signal_create(&w.line) == VX_OK && vx_signal_create(&w.stream) == VX_OK &&
          vx_signal_create(&w.ready) == VX_OK && vx_signal_create(&w.ping) == VX_OK);
    CHECK(vx_endpoint_create(&w.port) == VX_OK && vx_endpoint_create(&w.serves) == VX_OK);
    CHECK(vx_badge_create(w.port, 7, &w.service) == VX_OK);
    vx_fake_on_op(op);
}

[[maybe_unused]] static bool said(const char *text)
{
    for (const char *at = w.log; *at; at++)
        if (!strncmp(at, text, strlen(text)))
            return true;
    return false;
}

[[maybe_unused]] static uint64_t ready_bits(void)
{
    uint64_t bits = 0;
    (void)vx_signal_wait(w.ready, DRV_READY | DRV_STOPPED | DRV_PONG, 1, 0, &bits);
    return bits;
}

// devmgr asks bits of the driver.
[[maybe_unused]] static void ask(uint64_t bits)
{
    CHECK(vx_signal_raise(w.ping, bits) == VX_OK);
    run();
}

static void serve(const struct driver *driver)
{
    w.may_end = false;
    loop = drv_begin(driver);
    CHECK(ready_bits() == DRV_READY);
    vx_fake_serve(w.port, served, nullptr);
    CHECK(port_open(&client, w.self, w.service) == 0);
}

// Time passes to past the driver's deadline, or ns of it.
[[maybe_unused]] static void pass(uint64_t ns)
{
    w.now += ns;
    run();
}

[[maybe_unused]] static bool finished(struct queue_cqe *done)
{
    run();
    return port_wait(&client, done, 1);
}
