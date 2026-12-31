// SPDX-License-Identifier: BSD-2-Clause
// Against a model device: registers that keep what the spec says they keep, and
// a device side that reads the queue's memory as a device would.
#include <virtio/virtio.h>
#include <rt/string.h>
#include <rt/test.h>

static struct {
    uint64_t offered, taken;
    uint32_t feature_select, driver_select, status, generation;
    uint32_t queue_size, vector, enable, notified;
    uint64_t desc, avail, used, capacity;
    bool refuse_features, never_resets, no_vector, changing;
    uint16_t seen;
} d;

static uint32_t model_read(void *, enum virtio_region r, uint32_t at, unsigned width)
{
    CHECK(at % width == 0);
    if (r == VIRTIO_DEVICE) {
        if (d.changing) {
            d.capacity += 0x100000001;
            d.generation++;
            d.changing = false;
        }
        return (uint32_t)(d.capacity >> 8 * at);
    }
    switch (at) {
    case 0x04:
        return (uint32_t)(d.offered >> 32 * d.feature_select);
    case 0x14:
        return d.status;
    case 0x15:
        return d.generation;
    case 0x18:
        return d.queue_size;
    case 0x1a:
        return d.no_vector ? VIRTIO_NO_VECTOR : d.vector;
    case 0x1e:
        return 3;
    default:
        return 0;
    }
}

static void model_write(void *, enum virtio_region r, uint32_t at, unsigned width, uint32_t v)
{
    CHECK(at % width == 0);
    if (r == VIRTIO_NOTIFY) {
        CHECK(at == 12 && width == 2);
        d.notified++;
        return;
    }
    switch (at) {
    case 0x00:
        d.feature_select = v;
        break;
    case 0x08:
        d.driver_select = v;
        break;
    case 0x0c:
        d.taken |= (uint64_t)v << 32 * d.driver_select;
        break;
    case 0x14:
        if (!v && !d.never_resets)
            d.status = 0;
        else if (v)
            d.status = d.refuse_features ? v & ~8u : v;
        break;
    case 0x18:
        d.queue_size = v;
        break;
    case 0x1a:
        d.vector = v;
        break;
    case 0x1c:
        d.enable = v;
        break;
    case 0x20:
    case 0x24:
        d.desc |= (uint64_t)v << (at == 0x24 ? 32 : 0);
        break;
    case 0x28:
    case 0x2c:
        d.avail |= (uint64_t)v << (at == 0x2c ? 32 : 0);
        break;
    case 0x30:
    case 0x34:
        d.used |= (uint64_t)v << (at == 0x34 ? 32 : 0);
        break;
    default:
        break;
    }
}

static unsigned slept;

static void model_sleep(void *, uint32_t)
{
    slept++;
}

static const struct virtio_hw hw = {model_read, model_write, model_sleep, nullptr, 4};

static void reset_model(void)
{
    memset(&d, 0, sizeof d);
    d.offered = VIRTIO_F_VERSION_1 | VIRTIO_F_ACCESS_PLATFORM | 0x200;
    d.queue_size = 256;
}

static void test_negotiate(void)
{
    uint64_t took = 0;
    reset_model();
    d.status = 0x4f; // left running by an earlier instance
    CHECK(virtio_negotiate(&hw, VIRTIO_F_VERSION_1, 0x200 | 0x400, &took) == VIRTIO_OK);
    CHECK(took == (VIRTIO_F_VERSION_1 | 0x200) && d.taken == took && d.status == 0xb);
    virtio_ready(&hw);
    CHECK(d.status == 0xf && !virtio_needs_reset(&hw));
    reset_model();
    d.offered = 0x200;
    CHECK(virtio_negotiate(&hw, VIRTIO_F_VERSION_1, 0, &took) == VIRTIO_FEATURES);
    reset_model();
    d.refuse_features = true;
    CHECK(virtio_negotiate(&hw, VIRTIO_F_VERSION_1, 0, &took) == VIRTIO_FEATURES);
    reset_model();
    d.never_resets = true;
    d.status = 0xf;
    slept = 0;
    CHECK(virtio_reset(&hw) == VIRTIO_STUCK && slept == 1000);
    reset_model();
    d.capacity = 2048;
    d.changing = true; // a change between the two halves is read again
    CHECK(virtio_config64(&hw, 0) == d.capacity);
}

static _Alignas(16) uint8_t memory[VIRTQ_BYTES];

// The device's side: takes the next chain and says it wrote length.
static uint16_t device_take(struct virtq *q)
{
    CHECK(d.seen != q->avail[1]);
    return q->avail[2 + d.seen++ % q->size];
}

static void device_give(struct virtq *q, uint32_t id, uint32_t length)
{
    uint16_t at = q->used[1];
    volatile uint32_t *entry =
        (volatile uint32_t *)(volatile void *)(q->used + 2) + 2 * (at % q->size);
    entry[0] = id;
    entry[1] = length;
    q->used[1] = (uint16_t)(at + 1);
}

static void start(struct virtq *q, uint32_t size)
{
    reset_model();
    d.queue_size = size;
    memset(memory, 0, sizeof memory);
    CHECK(virtq_setup(&hw, q, 0, memory, 0x100000000, 2) == VIRTIO_OK);
}

static void test_queue(void)
{
    static struct virtq q;
    start(&q, 256);
    CHECK(q.size == VIRTQ_MAX && d.queue_size == VIRTQ_MAX && d.enable == 1 && d.vector == 2);
    CHECK(d.desc == 0x100000000 && d.avail == 0x100000400 && d.used == 0x100000800);

    static const struct virtq_segment three[3] = {
        {0x1000, 16, false}, {0x2000, 512, true}, {0x3000, 1, true}};
    int a, b;
    CHECK(virtq_add(&q, three, 3, &a) && virtq_add(&q, three, 3, &b));
    virtq_kick(&hw, &q);
    CHECK(d.notified == 1 && q.avail[1] == 2 && q.free_count == VIRTQ_MAX - 6);
    uint16_t first = device_take(&q), second = device_take(&q);
    CHECK(q.desc[first].flags == 1 && q.desc[q.desc[first].next].flags == 3);
    uint32_t written = 0;
    CHECK(!virtq_done(&q, &written));
    device_give(&q, second, 513); // out of order
    device_give(&q, first, 9999); // and more than it was given
    CHECK(virtq_done(&q, &written) == &b && written == 513);
    CHECK(virtq_done(&q, &written) == &a && written == 513);
    CHECK(q.free_count == VIRTQ_MAX && !q.broken);

    // Around the ring many times, every descriptor used.
    for (unsigned round = 0; round < 500; round++) {
        unsigned n = 0;
        while (virtq_add(&q, three, 3, &a))
            n++;
        CHECK(n == VIRTQ_MAX / 3);
        for (unsigned i = 0; i < n; i++)
            device_give(&q, device_take(&q), 1);
        for (unsigned i = 0; i < n; i++)
            CHECK(virtq_done(&q, &written) == &a);
    }
    CHECK(q.free_count == VIRTQ_MAX);

    // An id that is not in flight breaks the queue; a reset gets the rest back.
    CHECK(virtq_add(&q, three, 3, &a) && virtq_add(&q, three, 1, &b));
    device_give(&q, VIRTQ_MAX + 7, 0);
    CHECK(!virtq_done(&q, &written) && q.broken && !virtq_add(&q, three, 1, &b));
    void *x = virtq_reclaim(&q), *y = virtq_reclaim(&q);
    CHECK(((x == &a && y == &b) || (x == &b && y == &a)) && !virtq_reclaim(&q));

    // The same chain given back twice.
    start(&q, 8);
    CHECK(q.size == 8 && virtq_add(&q, three, 2, &a));
    uint16_t id = device_take(&q);
    device_give(&q, id, 0);
    device_give(&q, id, 0);
    CHECK(virtq_done(&q, &written) == &a && !virtq_done(&q, &written) && q.broken);

    reset_model();
    d.queue_size = 0;
    CHECK(virtq_setup(&hw, &q, 0, memory, 0, 0) == VIRTIO_QUEUE);
    d.queue_size = 64;
    d.no_vector = true;
    CHECK(virtq_setup(&hw, &q, 0, memory, 0, 1) == VIRTIO_QUEUE);
}

static uint8_t config[256];

static uint32_t config_read(void *, uint32_t at, unsigned width)
{
    uint32_t v = 0;
    for (unsigned i = 0; i < width && at + i < 256; i++)
        v |= (uint32_t)config[at + i] << 8 * i;
    return v;
}

static void capability(uint8_t at, uint8_t next, uint8_t type, uint8_t bar, uint32_t offset)
{
    uint8_t c[20] = {9, next, 20, type, bar, 0, 0, 0};
    memcpy(c + 8, &offset, 4);
    uint32_t length = 0x1000, multiplier = 4;
    memcpy(c + 12, &length, 4);
    memcpy(c + 16, &multiplier, 4);
    memcpy(config + at, c, sizeof c);
}

static void test_layout(void)
{
    memset(config, 0, sizeof config);
    config[0x06] = 0x10;
    config[0x34] = 0x40;
    capability(0x40, 0x54, 1, 4, 0);
    capability(0x54, 0x68, 2, 4, 0x3000);
    capability(0x68, 0x7c, 4, 4, 0x2000);
    capability(0x7c, 0x40, 1, 2, 0x9000); // a second, and the list loops
    struct virtio_layout l;
    CHECK(virtio_layout(config_read, nullptr, &l));
    CHECK(l.region[VIRTIO_COMMON].bar == 4 && !l.region[VIRTIO_COMMON].offset);
    CHECK(l.region[VIRTIO_NOTIFY].offset == 0x3000 && l.notify_multiplier == 4);
    CHECK(l.region[VIRTIO_DEVICE].offset == 0x2000 && !l.region[VIRTIO_ISR].length);
    capability(0x40, 0x54, 1, 7, 0); // no such BAR
    config[0x7d] = 0;
    config[0x7f] = 0; // and no other common
    CHECK(!virtio_layout(config_read, nullptr, &l));
}

int main(void)
{
    test_negotiate();
    test_queue();
    test_layout();
    return TEST_RESULT();
}
