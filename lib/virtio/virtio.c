// SPDX-License-Identifier: BSD-2-Clause
#include <virtio/virtio.h>
#include <rt/string.h>

// What orders the queue's memory against the device's reads and writes of it,
// and against the doorbell.
static inline void barrier(void)
{
#if __STDC_HOSTED__
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
#elif defined(__aarch64__)
    __asm__ volatile("dmb osh" ::: "memory");
#else
    __asm__ volatile("mfence" ::: "memory");
#endif
}

enum : uint32_t {
    COMMON_DEVICE_FEATURE_SELECT = 0x00,
    COMMON_DEVICE_FEATURE = 0x04,
    COMMON_DRIVER_FEATURE_SELECT = 0x08,
    COMMON_DRIVER_FEATURE = 0x0c,
    COMMON_STATUS = 0x14,
    COMMON_CONFIG_GENERATION = 0x15,
    COMMON_QUEUE_SELECT = 0x16,
    COMMON_QUEUE_SIZE = 0x18,
    COMMON_QUEUE_VECTOR = 0x1a,
    COMMON_QUEUE_ENABLE = 0x1c,
    COMMON_QUEUE_NOTIFY_OFF = 0x1e,
    COMMON_QUEUE_DESC = 0x20,
    COMMON_QUEUE_DRIVER = 0x28,
    COMMON_QUEUE_DEVICE = 0x30,
    COMMON_BYTES = 0x38,
};

#define STATUS_ACKNOWLEDGE 1u
#define STATUS_DRIVER 2u
#define STATUS_DRIVER_OK 4u
#define STATUS_FEATURES_OK 8u
#define STATUS_NEEDS_RESET 64u

#define DESC_NEXT 1u
#define DESC_WRITE 2u

#define CAP_VENDOR 0x09
#define CAPS_MAX 48

bool virtio_layout(uint32_t (*read)(void *ctx, uint32_t offset, unsigned width), void *ctx,
                   struct virtio_layout *out)
{
    memset(out, 0, sizeof *out);
    if (!(read(ctx, 0x06, 2) & 0x10))
        return false;
    uint32_t at = read(ctx, 0x34, 1) & 0xfc;
    for (unsigned i = 0; i < CAPS_MAX && at >= 0x40; i++) {
        if (read(ctx, at, 1) == CAP_VENDOR && at + 16 <= 256 && read(ctx, at + 2, 1) >= 16) {
            uint32_t type = read(ctx, at + 3, 1), bar = read(ctx, at + 4, 1);
            // The first of each type is the one preferred (§4.1.4).
            if (type >= 1 && type <= 4 && bar < 6 && !out->region[type - 1].length) {
                struct virtio_place p = {(uint8_t)bar, read(ctx, at + 8, 4), read(ctx, at + 12, 4)};
                if (type == 2 && at + 20 <= 256) {
                    out->region[1] = p;
                    out->notify_multiplier = read(ctx, at + 16, 4);
                } else if (type != 2) {
                    out->region[type - 1] = p;
                }
            }
        }
        at = read(ctx, at + 1, 1) & 0xfc;
    }
    return out->region[VIRTIO_COMMON].length >= COMMON_BYTES &&
           out->region[VIRTIO_NOTIFY].length >= 2 && out->region[VIRTIO_DEVICE].length;
}

static uint32_t common(const struct virtio_hw *hw, uint32_t offset, unsigned width)
{
    return hw->read(hw->ctx, VIRTIO_COMMON, offset, width);
}

static void set(const struct virtio_hw *hw, uint32_t offset, unsigned width, uint32_t v)
{
    hw->write(hw->ctx, VIRTIO_COMMON, offset, width, v);
}

enum virtio_error virtio_reset(const struct virtio_hw *hw)
{
    set(hw, COMMON_STATUS, 1, 0);
    for (unsigned ms = 0; common(hw, COMMON_STATUS, 1); ms++) {
        if (ms == 1000)
            return VIRTIO_STUCK;
        hw->sleep_us(hw->ctx, 1000);
    }
    return VIRTIO_OK;
}

enum virtio_error virtio_negotiate(const struct virtio_hw *hw, uint64_t required, uint64_t wanted,
                                   uint64_t *accepted)
{
    enum virtio_error error = virtio_reset(hw);
    if (error != VIRTIO_OK)
        return error;
    set(hw, COMMON_STATUS, 1, STATUS_ACKNOWLEDGE);
    set(hw, COMMON_STATUS, 1, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
    uint64_t offered = 0;
    for (unsigned half = 0; half < 2; half++) {
        set(hw, COMMON_DEVICE_FEATURE_SELECT, 4, half);
        offered |= (uint64_t)common(hw, COMMON_DEVICE_FEATURE, 4) << 32 * half;
    }
    if ((offered & required) != required)
        return VIRTIO_FEATURES;
    uint64_t take = offered & (required | wanted);
    for (unsigned half = 0; half < 2; half++) {
        set(hw, COMMON_DRIVER_FEATURE_SELECT, 4, half);
        set(hw, COMMON_DRIVER_FEATURE, 4, (uint32_t)(take >> 32 * half));
    }
    set(hw, COMMON_STATUS, 1, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (!(common(hw, COMMON_STATUS, 1) & STATUS_FEATURES_OK))
        return VIRTIO_FEATURES;
    *accepted = take;
    return VIRTIO_OK;
}

void virtio_ready(const struct virtio_hw *hw)
{
    set(hw, COMMON_STATUS, 1,
        STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);
}

bool virtio_needs_reset(const struct virtio_hw *hw)
{
    return common(hw, COMMON_STATUS, 1) & STATUS_NEEDS_RESET;
}

uint32_t virtio_config32(const struct virtio_hw *hw, uint32_t offset)
{
    return hw->read(hw->ctx, VIRTIO_DEVICE, offset, 4);
}

uint64_t virtio_config64(const struct virtio_hw *hw, uint32_t offset)
{
    uint64_t v = 0;
    for (unsigned tries = 0; tries < 8; tries++) {
        uint32_t before = common(hw, COMMON_CONFIG_GENERATION, 1);
        v = virtio_config32(hw, offset) | (uint64_t)virtio_config32(hw, offset + 4) << 32;
        if (common(hw, COMMON_CONFIG_GENERATION, 1) == before)
            break;
    }
    return v;
}

static void set64(const struct virtio_hw *hw, uint32_t offset, uint64_t v)
{
    set(hw, offset, 4, (uint32_t)v);
    set(hw, offset + 4, 4, (uint32_t)(v >> 32));
}

// Table, then available ring, then used ring, each where §2.7 wants it.
#define AVAIL_AT (16u * VIRTQ_MAX)
#define USED_AT (AVAIL_AT + 1024u)
static_assert(AVAIL_AT + 6 + 2 * VIRTQ_MAX <= USED_AT);
static_assert(USED_AT + 6 + 8 * VIRTQ_MAX <= VIRTQ_BYTES);

enum virtio_error virtq_setup(const struct virtio_hw *hw, struct virtq *q, uint16_t index,
                              void *memory, uint64_t address, uint16_t vector)
{
    set(hw, COMMON_QUEUE_SELECT, 2, index);
    uint32_t size = common(hw, COMMON_QUEUE_SIZE, 2);
    if (!size)
        return VIRTIO_QUEUE;
    size = size < VIRTQ_MAX ? size : VIRTQ_MAX;
    while (size & (size - 1)) // the largest power of two in it
        size &= size - 1;
    if (size < 4)
        return VIRTIO_QUEUE;
    uint8_t *base = memory;
    *q = (struct virtq){.desc = (volatile struct virtq_desc *)(void *)base,
                        .avail = (volatile uint16_t *)(void *)(base + AVAIL_AT),
                        .used = (volatile uint16_t *)(void *)(base + USED_AT),
                        .index = index,
                        .size = (uint16_t)size,
                        .free_count = (uint16_t)size};
    for (unsigned i = 0; i < size; i++)
        q->next[i] = (uint16_t)(i + 1);
    set(hw, COMMON_QUEUE_SIZE, 2, size);
    set(hw, COMMON_QUEUE_VECTOR, 2, vector);
    // A device with no vector to give answers NO_VECTOR (§4.1.5.1.2).
    if (common(hw, COMMON_QUEUE_VECTOR, 2) != vector)
        return VIRTIO_QUEUE;
    set64(hw, COMMON_QUEUE_DESC, address);
    set64(hw, COMMON_QUEUE_DRIVER, address + AVAIL_AT);
    set64(hw, COMMON_QUEUE_DEVICE, address + USED_AT);
    q->notify_at = (uint16_t)common(hw, COMMON_QUEUE_NOTIFY_OFF, 2);
    set(hw, COMMON_QUEUE_ENABLE, 2, 1);
    return VIRTIO_OK;
}

bool virtq_add(struct virtq *q, const struct virtq_segment *segment, unsigned n, void *cookie)
{
    if (q->broken || !n || n > q->free_count || !cookie)
        return false;
    uint16_t head = q->free_head, at = head, last = head;
    uint32_t takes = 0;
    for (unsigned i = 0; i < n; i++) {
        q->desc[at].address = segment[i].address;
        q->desc[at].length = segment[i].length;
        q->desc[at].flags =
            (uint16_t)((i + 1 < n ? DESC_NEXT : 0) | (segment[i].device_writes ? DESC_WRITE : 0));
        q->desc[at].next = i + 1 < n ? q->next[at] : 0;
        if (segment[i].device_writes)
            takes += segment[i].length;
        last = at;
        at = q->next[at];
    }
    q->free_head = q->next[last];
    q->free_count = (uint16_t)(q->free_count - n);
    q->count[head] = (uint16_t)n;
    q->cookie[head] = cookie;
    q->takes[head] = takes;
    q->avail[2 + q->available % q->size] = head;
    barrier(); // the chain before the index that shows it
    q->avail[1] = ++q->available;
    return true;
}

void virtq_kick(const struct virtio_hw *hw, struct virtq *q)
{
    barrier(); // the index before the device's flag is read, and the doorbell
    if (!(q->used[0] & 1))
        hw->write(hw->ctx, VIRTIO_NOTIFY, q->notify_at * hw->notify_multiplier, 2, q->index);
}

// Gives the chain headed at head back to the free list.
static void *take(struct virtq *q, uint16_t head)
{
    uint16_t last = head;
    for (unsigned i = 1; i < q->count[head]; i++)
        last = q->next[last];
    q->next[last] = q->free_head;
    q->free_head = head;
    q->free_count = (uint16_t)(q->free_count + q->count[head]);
    q->count[head] = 0;
    void *cookie = q->cookie[head];
    q->cookie[head] = nullptr;
    return cookie;
}

void *virtq_done(struct virtq *q, uint32_t *written)
{
    if (q->broken || q->used[1] == q->seen)
        return nullptr;
    barrier(); // the index before the entry it covers
    volatile const uint32_t *entry =
        (volatile const uint32_t *)(const volatile void *)(q->used + 2) + 2 * (q->seen % q->size);
    uint32_t id = entry[0], length = entry[1];
    q->seen++;
    if (id >= q->size || !q->count[id]) {
        q->broken = true;
        return nullptr;
    }
    uint32_t takes = q->takes[id];
    *written = length < takes ? length : takes;
    return take(q, (uint16_t)id);
}

void *virtq_reclaim(struct virtq *q)
{
    for (uint16_t i = 0; i < q->size; i++)
        if (q->count[i])
            return take(q, i);
    return nullptr;
}
