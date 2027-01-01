// SPDX-License-Identifier: BSD-2-Clause
#include <ring/ring.h>
#include <rt/string.h>

#define PRODUCER_AT 0
#define CONSUMER_AT 128
#define WAITING_AT 8
#define HEADER_AT 256
#define SLOT_SIZE_MAX 65536u
#define SLOT_COUNT_MAX (1u << 20)

static mc_u64 *cursor(const struct ring *r, unsigned line)
{
    return (mc_u64 *)(r->base + line);
}

static mc_u32 *waiting(const struct ring *r, unsigned line)
{
    return (mc_u32 *)(r->base + line + WAITING_AT);
}

static uint8_t *slot_at(const struct ring *r, uint64_t at)
{
    return r->base + RING_SLOTS_AT + (size_t)(at & (r->slot_count - 1)) * r->slot_size;
}

static unsigned my_line(const struct ring *r)
{
    return r->role == RING_PRODUCER ? PRODUCER_AT : CONSUMER_AT;
}

static unsigned peer_line(const struct ring *r)
{
    return r->role == RING_PRODUCER ? CONSUMER_AT : PRODUCER_AT;
}

bool ring_shape_valid(const struct ring_shape *s)
{
    if (s->flags & ~(RING_OVERWRITE | RING_BYTE_STREAM) ||
        s->flags == (RING_OVERWRITE | RING_BYTE_STREAM))
        return false;
    if (!s->slot_size || s->slot_size % 8 || s->slot_size > SLOT_SIZE_MAX)
        return false;
    if (((s->flags & RING_BYTE_STREAM) && s->slot_size <= 8) ||
        ((s->flags & RING_OVERWRITE) && s->slot_size <= 8))
        return false;
    return s->slot_count && s->slot_count <= SLOT_COUNT_MAX &&
           !(s->slot_count & (s->slot_count - 1));
}

size_t ring_bytes(const struct ring_shape *s)
{
    return RING_SLOTS_AT + (size_t)s->slot_size * s->slot_count;
}

void ring_create(void *base, const struct ring_shape *s)
{
    struct ring_header h = {
        .magic = RING_MAGIC,
        .version = RING_VERSION,
        .flags = s->flags,
        .slot_size = s->slot_size,
        .slot_count = s->slot_count,
        .format = s->format,
    };
    memcpy((uint8_t *)base + HEADER_AT, &h, sizeof h);
}

static bool header_matches(const void *base, size_t length, const struct ring_shape *expect)
{
    if (!ring_shape_valid(expect) || length < ring_bytes(expect))
        return false;
    struct ring_header h;
    memcpy(&h, (const uint8_t *)base + HEADER_AT, sizeof h);
    return h.magic == RING_MAGIC && h.version == RING_VERSION && h.flags == expect->flags &&
           h.slot_size == expect->slot_size && h.slot_count == expect->slot_count &&
           h.format == expect->format;
}

bool ring_attach(struct ring *r, void *base, size_t length, const struct ring_shape *expect,
                 enum ring_role role)
{
    if ((uintptr_t)base % 8 || !header_matches(base, length, expect))
        return false;
    *r = (struct ring){.base = base,
                       .slot_size = expect->slot_size,
                       .slot_count = expect->slot_count,
                       .flags = expect->flags,
                       .role = role};
    r->mine = mc_load(cursor(r, my_line(r)), memory_order_relaxed);
    if (expect->flags & RING_OVERWRITE)
        return role == RING_PRODUCER;
    uint64_t producer = mc_load(cursor(r, PRODUCER_AT), memory_order_acquire);
    uint64_t consumer = mc_load(cursor(r, CONSUMER_AT), memory_order_acquire);
    return producer - consumer <= r->slot_count;
}

// Slots this side can use now: free ones for the producer, filled ones for the
// consumer. A cursor that says otherwise breaks the ring.
static uint64_t usable(struct ring *r)
{
    if (r->broken)
        return 0;
    uint64_t peer = mc_load(cursor(r, peer_line(r)), memory_order_acquire);
    uint64_t filled = r->role == RING_PRODUCER ? r->mine - peer : peer - r->mine;
    if (filled > r->slot_count) {
        r->broken = true;
        return 0;
    }
    return r->role == RING_PRODUCER ? r->slot_count - filled : filled;
}

static void advance(struct ring *r, bool *ring_peer)
{
    r->mine++;
    mc_store(cursor(r, my_line(r)), r->mine, memory_order_release);
    mc_fence(memory_order_seq_cst);
    *ring_peer = mc_load(waiting(r, peer_line(r)), memory_order_relaxed) != 0;
}

void *ring_produce(struct ring *r)
{
    return usable(r) ? slot_at(r, r->mine) : nullptr;
}

void ring_publish(struct ring *r, bool *ring_peer)
{
    advance(r, ring_peer);
}

const void *ring_consume(struct ring *r)
{
    return usable(r) ? slot_at(r, r->mine) : nullptr;
}

void ring_release(struct ring *r, bool *ring_peer)
{
    advance(r, ring_peer);
}

bool ring_wait_begin(struct ring *r)
{
    mc_store(waiting(r, my_line(r)), 1u, memory_order_relaxed);
    mc_fence(memory_order_seq_cst);
    if (usable(r) || r->broken) {
        ring_wait_end(r);
        return false;
    }
    return true;
}

void ring_wait_end(struct ring *r)
{
    mc_store(waiting(r, my_line(r)), 0u, memory_order_relaxed);
}

const void *ring_wait_word(const struct ring *r, uint32_t *expected)
{
    // The low half of the peer's cursor: it changes with every slot.
    uint64_t still = r->role == RING_PRODUCER ? r->mine - r->slot_count : r->mine;
    *expected = (uint32_t)still;
    return r->base + peer_line(r);
}

// Payload words that a lapping writer may change under a reader are atomics.
static void words_out(uint8_t *slot, const uint8_t *from, size_t n, size_t size)
{
    for (size_t at = 8; at < size; at += 8) {
        uint64_t word = 0;
        if (at - 8 < n)
            memcpy(&word, from + (at - 8), n - (at - 8) < 8 ? n - (at - 8) : 8);
        mc_store((mc_u64 *)(slot + at), word, memory_order_relaxed);
    }
}

void ring_write(struct ring *r, const void *payload, size_t n)
{
    uint8_t *slot = slot_at(r, r->mine);
    mc_u64 *seq = (mc_u64 *)slot;
    mc_store(seq, UINT64_MAX, memory_order_relaxed);
    mc_fence(memory_order_release);
    words_out(slot, payload, n, r->slot_size);
    mc_store(seq, r->mine, memory_order_release);
    r->mine++;
    mc_store(cursor(r, PRODUCER_AT), r->mine, memory_order_release);
}

bool ring_reader_attach(struct ring_reader *rd, void *base, size_t length,
                        const struct ring_shape *expect)
{
    if ((uintptr_t)base % 8 || !(expect->flags & RING_OVERWRITE) ||
        !header_matches(base, length, expect))
        return false;
    *rd = (struct ring_reader){.ring = {.base = base,
                                        .slot_size = expect->slot_size,
                                        .slot_count = expect->slot_count,
                                        .flags = expect->flags,
                                        .role = RING_CONSUMER}};
    uint64_t tail = mc_load(cursor(&rd->ring, PRODUCER_AT), memory_order_acquire);
    rd->next = tail > expect->slot_count ? tail - expect->slot_count : 0;
    return true;
}

bool ring_read(struct ring_reader *rd, void *out)
{
    struct ring *r = &rd->ring;
    uint64_t tail = mc_load(cursor(r, PRODUCER_AT), memory_order_acquire);
    // Bounded: a writer faster than this reader must not hold it here.
    for (unsigned tries = 0; tries < 8 && rd->next < tail; tries++) {
        if (tail - rd->next > r->slot_count) {
            rd->dropped += tail - r->slot_count - rd->next;
            rd->next = tail - r->slot_count;
        }
        uint8_t *slot = slot_at(r, rd->next);
        mc_u64 *seq = (mc_u64 *)slot;
        if (mc_load(seq, memory_order_acquire) == rd->next) {
            for (size_t at = 8; at < r->slot_size; at += 8) {
                uint64_t word = mc_load((mc_u64 *)(slot + at), memory_order_relaxed);
                memcpy((uint8_t *)out + (at - 8), &word, 8);
            }
            mc_fence(memory_order_acquire);
            if (mc_load(seq, memory_order_relaxed) == rd->next) {
                rd->next++;
                return true;
            }
        }
        rd->dropped++;
        rd->next++;
    }
    return false;
}

struct stream_slot {
    uint32_t length, flags;
};

static size_t stream_room(const struct ring *r)
{
    return r->slot_size - sizeof(struct stream_slot);
}

size_t ring_stream_write(struct ring *r, const void *data, size_t n, bool *ring_peer)
{
    const uint8_t *from = data;
    size_t done = 0;
    *ring_peer = false;
    while (done < n) {
        uint8_t *slot = ring_produce(r);
        if (!slot)
            break;
        size_t take = n - done < stream_room(r) ? n - done : stream_room(r);
        struct stream_slot head = {.length = (uint32_t)take};
        memcpy(slot, &head, sizeof head);
        memcpy(slot + sizeof head, from + done, take);
        bool wake;
        ring_publish(r, &wake);
        *ring_peer |= wake;
        done += take;
    }
    return done;
}

bool ring_stream_end(struct ring *r, bool *ring_peer)
{
    uint8_t *slot = ring_produce(r);
    *ring_peer = false;
    if (!slot)
        return false;
    struct stream_slot head = {.flags = RING_STREAM_END};
    memcpy(slot, &head, sizeof head);
    ring_publish(r, ring_peer);
    return true;
}

size_t ring_stream_read(struct ring *r, void *out, size_t n, bool *end, bool *ring_peer)
{
    uint8_t *to = out;
    size_t done = 0;
    *end = false;
    *ring_peer = false;
    // At most a ring's worth: a peer that keeps publishing empty slots would else
    // hold the call for ever.
    uint32_t taken = 0;
    while ((done < n || n == 0) && taken < r->slot_count) {
        const uint8_t *slot = ring_consume(r);
        if (!slot)
            break;
        if (!r->head_taken) {
            struct stream_slot head;
            memcpy(&head, slot, sizeof head);
            if (head.length > stream_room(r) || head.flags & ~RING_STREAM_END) {
                r->broken = true;
                break;
            }
            r->head_taken = true;
            r->head_length = head.length;
            r->head_flags = head.flags;
            r->head_used = 0;
        }
        size_t left = r->head_length - r->head_used;
        size_t take = left < n - done ? left : n - done;
        memcpy(to + done, slot + sizeof(struct stream_slot) + r->head_used, take);
        done += take;
        r->head_used += (uint32_t)take;
        if (r->head_used < r->head_length)
            break;
        *end = r->head_flags & RING_STREAM_END;
        r->head_taken = false;
        bool wake;
        ring_release(r, &wake);
        *ring_peer |= wake;
        taken++;
        if (*end || n == 0)
            break;
    }
    return done;
}
