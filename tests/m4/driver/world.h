// SPDX-License-Identifier: BSD-2-Clause
// What a driver's instance stands in: the runtime it calls, its grant, an IOMMU
// stream, and a virtio device that reads its queues' memory through the stream.
#pragma once
#include <drvvirtio/drvvirtio.h>
#include <drvhost/drvhost.h>
#include <rt/format.h>
#include <rt/string.h>
#include <rt/test.h>
#include <setjmp.h>
#include <stdlib.h>
#include <sysfake/fake.h>

#define SECOND UINT64_C(1000000000)
#define DISK_SECTORS 2048u
#define MAPPINGS 64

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
    struct vx_stream_fault fault[32];
    unsigned faults;
    // What the driver said, and how it ended.
    char log[4096];
    jmp_buf ended;
    bool may_end;
    uint64_t code;
} w;

// The device keeps its state from one instance of its driver to the next.
static struct {
    uint32_t type; // 2 block, 1 network
    uint32_t status, feature_select, driver_select, select;
    uint64_t features, taken;
    struct {
        uint32_t size, enable, vector;
        uint64_t desc, avail, used;
        uint16_t seen;
    } queue[2];
    bool silent; // takes nothing from its queues
    bool gone;   // unplugged: all ones, and deaf
    unsigned resets, taken_while_running;
    uint8_t disk[DISK_SECTORS * 512];
    uint8_t sent[2048];
    uint32_t sent_length;
} dev;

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
    {"mmio config 0 4096", &w.config}, {"mmio bar0 0 4096", &w.bar}, {"irq vec 0 1", &w.line},
    {"stream dma 0 0", &w.stream},     {"port class 0 0", &w.port},  {"ready signal 0 0", &w.ready},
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

// ---- the device ----

// Whether a chain it has not finished names iova: it may still write there.
static bool holds(uint64_t iova, uint64_t bytes);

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

// The next chain of queue q not yet taken: its head, or -1.
static int next_chain(unsigned q)
{
    if (dev.gone || !(dev.status & 4) || !dev.queue[q].enable)
        return -1;
    const uint16_t *avail = (const void *)reach(dev.queue[q].avail, 4 + 2 * dev.queue[q].size, 1);
    if (!avail || avail[1] == dev.queue[q].seen)
        return -1;
    return avail[2 + dev.queue[q].seen++ % dev.queue[q].size];
}

static unsigned chain(unsigned q, int head, struct virtq_desc *out, unsigned max)
{
    const struct virtq_desc *table =
        (const void *)reach(dev.queue[q].desc, 16 * dev.queue[q].size, 1);
    unsigned n = 0;
    for (unsigned at = (unsigned)head; table && n < max; at = table[at].next) {
        out[n++] = table[at];
        if (!(table[at].flags & 1))
            break;
    }
    return n;
}

static bool holds(uint64_t iova, uint64_t bytes)
{
    for (unsigned q = 0; q < 2; q++) {
        if (dev.gone || !(dev.status & 4) || !dev.queue[q].enable)
            continue;
        const uint16_t *avail = (const void *)reach(dev.queue[q].avail, 4, 1);
        const uint16_t *used = (const void *)reach(dev.queue[q].used, 4, 1);
        if (!avail || !used)
            continue;
        for (uint16_t i = used[1]; i != avail[1]; i++) {
            struct virtq_desc d[18];
            const uint16_t *ring = avail + 2;
            unsigned n = chain(q, ring[i % dev.queue[q].size], d, 18);
            for (unsigned k = 0; k < n; k++)
                if (d[k].address < iova + bytes && iova < d[k].address + d[k].length)
                    return true;
        }
    }
    return false;
}

static void used(unsigned q, int head, uint32_t written)
{
    uint16_t *ring = (void *)reach(dev.queue[q].used, 4 + 8 * dev.queue[q].size, 2);
    if (!ring)
        return;
    uint32_t *entry = (uint32_t *)(void *)(ring + 2) + 2 * (ring[1] % dev.queue[q].size);
    entry[0] = (uint32_t)head;
    entry[1] = written;
    ring[1]++;
    (void)vx_signal_raise(w.line, 1);
}

static void block_work(void)
{
    for (int head; (head = next_chain(0)) >= 0;) {
        struct virtq_desc d[18];
        unsigned n = chain(0, head, d, 18);
        CHECK(n >= 2);
        const uint32_t *header = (const void *)reach(d[0].address, 16, 1);
        if (!header)
            continue;
        uint32_t type = header[0];
        uint64_t sector = header[2] | (uint64_t)header[3] << 32, written = 0;
        uint8_t *disk = dev.disk + sector * 512;
        for (unsigned i = 1; i + 1 < n; i++) {
            uint8_t *at = reach(d[i].address, d[i].length, type ? 1 : 2);
            CHECK(sector < DISK_SECTORS && d[i].length <= sizeof dev.disk - sector * 512);
            if (at && type)
                memcpy(disk, at, d[i].length);
            else if (at)
                memcpy(at, disk, d[i].length), written += d[i].length;
            disk += d[i].length;
        }
        uint8_t *status = reach(d[n - 1].address, 1, 2);
        if (status)
            *status = 0, written++;
        used(0, head, (uint32_t)written);
    }
}

static void send_work(void)
{
    for (int head; (head = next_chain(1)) >= 0;) {
        struct virtq_desc d[18];
        unsigned n = chain(1, head, d, 18);
        dev.sent_length = 0;
        for (unsigned i = 1; i < n; i++) {
            const uint8_t *at = reach(d[i].address, d[i].length, 1);
            if (at && dev.sent_length + d[i].length <= sizeof dev.sent) {
                memcpy(dev.sent + dev.sent_length, at, d[i].length);
                dev.sent_length += d[i].length;
            }
        }
        used(1, head, 0);
    }
}

// A frame arrives, into the next receive buffer.
[[maybe_unused]] static bool arrives(const uint8_t *frame, uint32_t length)
{
    int head = next_chain(0);
    if (head < 0)
        return false;
    struct virtq_desc d;
    CHECK(chain(0, head, &d, 1) == 1 && d.length >= 12 + length);
    uint8_t *at = reach(d.address, 12 + length, 2);
    if (at) {
        memset(at, 0, 12);
        memcpy(at + 12, frame, length);
    }
    used(0, head, at ? 12 + length : 0);
    return true;
}

static uint32_t model_read(void *, enum virtio_region r, uint32_t at, unsigned width)
{
    if (dev.gone)
        return UINT32_MAX >> (32 - 8 * width);
    if (r == VIRTIO_DEVICE) {
        // Block: the capacity. Network: the MAC, then the link's status.
        static const uint32_t mac[2] = {0x12005452, 0x00015634};
        return dev.type == 2 ? (at ? 0 : DISK_SECTORS) : mac[at / 4 % 2];
    }
    switch (at) {
    case 0x04:
        return (uint32_t)(dev.features >> 32 * dev.feature_select);
    case 0x14:
        return dev.status;
    case 0x18:
        return dev.queue[dev.select].size;
    case 0x1a:
        return dev.queue[dev.select].vector;
    case 0x1e:
        return dev.select;
    default:
        return 0;
    }
}

static void model_write(void *, enum virtio_region r, uint32_t at, unsigned, uint32_t v)
{
    if (dev.gone)
        return;
    if (r == VIRTIO_NOTIFY) {
        if (dev.silent)
            return;
        if (dev.type == 2)
            block_work();
        else if (at == 4)
            send_work();
        return;
    }
    uint64_t *address = nullptr;
    switch (at) {
    case 0x00:
        dev.feature_select = v;
        break;
    case 0x08:
        dev.driver_select = v;
        break;
    case 0x0c:
        dev.taken |= (uint64_t)v << 32 * dev.driver_select;
        break;
    case 0x14:
        if (!v) {
            // Reset: it forgets its queues and whatever was in them.
            dev.resets++;
            dev.status = 0;
            dev.taken = 0;
            memset(dev.queue, 0, sizeof dev.queue);
            dev.queue[0].size = dev.queue[1].size = 64;
        } else {
            if (v == 1 && dev.status & 4)
                dev.taken_while_running++;
            dev.status = v;
        }
        break;
    case 0x16:
        dev.select = v % 2;
        break;
    case 0x18:
        dev.queue[dev.select].size = v;
        break;
    case 0x1a:
        dev.queue[dev.select].vector = v;
        break;
    case 0x1c:
        dev.queue[dev.select].enable = v;
        break;
    case 0x20:
    case 0x24:
        address = &dev.queue[dev.select].desc;
        break;
    case 0x28:
    case 0x2c:
        address = &dev.queue[dev.select].avail;
        break;
    case 0x30:
    case 0x34:
        address = &dev.queue[dev.select].used;
        break;
    default:
        break;
    }
    if (address)
        *address = at & 4 ? (*address & UINT32_MAX) | (uint64_t)v << 32 : v;
}

static void model_sleep(void *, uint32_t us)
{
    drv_sleep_us(us);
}

bool drv_virtio_start(struct drv_virtio *v, struct drv *d)
{
    *v = (struct drv_virtio){.drv = d, .hw = {model_read, model_write, model_sleep, nullptr, 4}};
    return !dev.gone;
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
        *(struct vx_segment *)(uintptr_t)a[5] = (struct vx_segment){w.map[i].iova, bytes};
        r->r1 = 1;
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

static void run(void)
{
    for (unsigned i = 0; i < 100 && dispatch_step(loop, 1) == VX_OK; i++) {
    }
}

static void served(void *, struct handle)
{
    run();
}

// The device as it is found at power on.
static void device(uint32_t type)
{
    memset(&dev, 0, sizeof dev);
    dev.type = type;
    dev.features = VIRTIO_F_VERSION_1 | VIRTIO_F_ACCESS_PLATFORM |
                   (type == 2 ? UINT64_C(1) << 9 : UINT64_C(1) << 5);
    dev.queue[0].size = dev.queue[1].size = 64;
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

static bool said(const char *text)
{
    for (const char *at = w.log; *at; at++)
        if (!strncmp(at, text, strlen(text)))
            return true;
    return false;
}

static uint64_t ready_bits(void)
{
    uint64_t bits = 0;
    (void)vx_signal_wait(w.ready, DRV_READY | DRV_STOPPED | DRV_PONG, 1, 0, &bits);
    return bits;
}

// devmgr asks bits of the driver.
static void ask(uint64_t bits)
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
static void pass(uint64_t ns)
{
    w.now += ns;
    run();
}

static bool finished(struct queue_cqe *done)
{
    run();
    return port_wait(&client, done, 1);
}
