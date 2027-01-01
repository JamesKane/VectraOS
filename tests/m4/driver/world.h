// SPDX-License-Identifier: BSD-2-Clause
// A virtio device that reads its queues' memory through the stream, and the
// rest of what its driver stands in (world_core.h).
#pragma once
#include <drvvirtio/drvvirtio.h>
#define WORLD_BAR "mmio bar0"
#include "world_core.h"

#define DISK_SECTORS 2048u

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
    bool link_down;
    unsigned resets, taken_while_running;
    uint8_t disk[DISK_SECTORS * 512];
    uint8_t sent[2048];
    uint32_t sent_length;
} dev;

// ---- the device ----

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
        if (dev.type != 2 && at && dev.link_down)
            return 0x00005634;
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

// The device as it is found at power on.
static void device(uint32_t type)
{
    memset(&dev, 0, sizeof dev);
    dev.type = type;
    dev.features = VIRTIO_F_VERSION_1 | VIRTIO_F_ACCESS_PLATFORM |
                   (type == 2 ? UINT64_C(1) << 9 : UINT64_C(1) << 5);
    dev.queue[0].size = dev.queue[1].size = 64;
}
