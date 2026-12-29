// SPDX-License-Identifier: BSD-2-Clause
// A state slot is a sequence lock. The producer writes it at any time, and puts
// an entry in the ring only if the last entry for its key has been taken; the
// consumer takes the entry first and reads the slot after. The fences between
// make sure one of the two sees the other: either the consumer reads the new
// value, or the producer sees its entry gone and puts another.
#include <queue/queue.h>
#include <rt/string.h>
#include <stdatomic.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

#define ENTRY 128u
#define FORMAT UINT64_C(0x3145554555) // "UEUE1"

// What a ring slot holds.
struct entry {
    uint16_t kind, key;
    uint32_t size;
    uint64_t time;
    uint32_t blob, zero; // 0: the data follows; else 1 + the blob that has it
};
static_assert(sizeof(struct entry) == 24);
#define INLINE (ENTRY - sizeof(struct entry))

struct state {
    _Atomic uint32_t seq; // odd while being written
    uint32_t size;
    uint64_t time;
    uint8_t data[QUEUE_STATE_MAX];
};
static_assert(sizeof(struct state) == 256);

#define RING_SIZE (RING_SLOTS_AT + QUEUE_SLOTS * ENTRY)
#define STATES_AT RING_SIZE
#define BLOBS_AT (STATES_AT + QUEUE_STATES * sizeof(struct state))
static_assert(BLOBS_AT + QUEUE_BLOBS * QUEUE_EVENT_MAX <= QUEUE_AREA);

// Edges leave room for one entry of each state key and one LOST, so that those
// can always be put.
#define EDGES (QUEUE_SLOTS - QUEUE_STATES - 1)

static const struct ring_shape shape = {
    .slot_size = ENTRY, .slot_count = QUEUE_SLOTS, .format = FORMAT};

// Shared payloads are copied a word at a time: the peer may be writing them.
static void copy_out(void *to, const void *from, size_t n)
{
    const volatile uint64_t *in = from;
    uint8_t *out = to;
    for (size_t at = 0; at < n; at += 8) {
        uint64_t word = in[at / 8];
        memcpy(out + at, &word, n - at < 8 ? n - at : 8);
    }
}

static void copy_in(void *to, const void *from, size_t n)
{
    volatile uint64_t *out = to;
    const uint8_t *in = from;
    for (size_t at = 0; at < n; at += 8) {
        uint64_t word = 0;
        memcpy(&word, in + at, n - at < 8 ? n - at : 8);
        out[at / 8] = word;
    }
}

void queue_create(void *area)
{
    ring_create(area, &shape);
}

bool queue_producer_attach(struct queue_producer *p, void *area, size_t length)
{
    *p = (struct queue_producer){.area = area};
    return length >= QUEUE_AREA && ring_attach(&p->ring, area, RING_SIZE, &shape, RING_PRODUCER);
}

bool queue_consumer_attach(struct queue_consumer *c, void *area, size_t length)
{
    *c = (struct queue_consumer){.area = area};
    return length >= QUEUE_AREA && ring_attach(&c->ring, area, RING_SIZE, &shape, RING_CONSUMER);
}

// The consumer's cursor. False, and the ring is broken, if it cannot be right.
static bool taken(struct queue_producer *p, uint64_t *cursor)
{
    atomic_thread_fence(memory_order_seq_cst);
    *cursor =
        atomic_load_explicit((_Atomic uint64_t *)(void *)(p->area + 128), memory_order_acquire);
    if (p->ring.mine - *cursor > QUEUE_SLOTS)
        p->ring.broken = true;
    return !p->ring.broken;
}

// An entry put at position at - 1 is still the consumer's to take.
static bool outstanding(uint64_t at, uint64_t cursor)
{
    return at && cursor < at;
}

static bool put(struct queue_producer *p, const struct entry *e, const void *data, bool *ring_peer)
{
    uint8_t *slot = ring_produce(&p->ring);
    if (!slot) {
        p->ring.broken = true; // the reserve makes this the consumer's doing
        return false;
    }
    copy_in(slot, e, sizeof *e);
    if (data && !e->blob)
        copy_in(slot + sizeof *e, data, e->size);
    p->kinds[p->ring.mine % QUEUE_SLOTS] = (uint8_t)e->kind;
    bool peer;
    ring_publish(&p->ring, &peer);
    *ring_peer = *ring_peer || peer;
    return true;
}

static enum queue_status lose(struct queue_producer *p, uint64_t cursor, uint64_t time,
                              bool *ring_peer)
{
    if (outstanding(p->lost_at, cursor))
        return QUEUE_DROPPED;
    struct entry e = {.kind = QUEUE_LOST, .time = time};
    if (!put(p, &e, nullptr, ring_peer))
        return QUEUE_BROKEN;
    p->lost_at = p->ring.mine;
    return QUEUE_DROPPED;
}

enum queue_status queue_post_edge(struct queue_producer *p, const void *data, size_t size,
                                  uint64_t time, bool *ring_peer)
{
    *ring_peer = false;
    if (size > QUEUE_EVENT_MAX)
        return QUEUE_TOO_BIG;
    uint64_t cursor;
    if (!taken(p, &cursor))
        return QUEUE_BROKEN;
    // While a LOST is unread every edge after it is lost with those before: the
    // reader starts again when it sees it, and one record says so.
    if (outstanding(p->lost_at, cursor))
        return QUEUE_DROPPED;
    unsigned edges = 0;
    for (uint64_t at = cursor; at != p->ring.mine; at++)
        edges += p->kinds[at % QUEUE_SLOTS] == QUEUE_EDGE;
    if (edges >= EDGES)
        return lose(p, cursor, time, ring_peer);
    struct entry e = {.kind = QUEUE_EDGE, .size = (uint32_t)size, .time = time};
    unsigned blob = 0;
    if (size > INLINE) {
        while (blob < QUEUE_BLOBS && outstanding(p->blob_at[blob], cursor))
            blob++;
        if (blob == QUEUE_BLOBS)
            return lose(p, cursor, time, ring_peer);
        copy_in(p->area + BLOBS_AT + blob * QUEUE_EVENT_MAX, data, size);
        e.blob = blob + 1;
    }
    if (!put(p, &e, data, ring_peer))
        return QUEUE_BROKEN;
    if (e.blob)
        p->blob_at[blob] = p->ring.mine;
    return QUEUE_OK;
}

enum queue_status queue_post_state(struct queue_producer *p, unsigned key, const void *data,
                                   size_t size, uint64_t time, bool *ring_peer)
{
    *ring_peer = false;
    if (size > QUEUE_STATE_MAX || key >= QUEUE_STATES)
        return QUEUE_TOO_BIG;
    struct state *s = (struct state *)(void *)(p->area + STATES_AT) + key;
    // Odd whatever the peer left there.
    uint32_t seq = atomic_load_explicit(&s->seq, memory_order_relaxed) | 1;
    atomic_store_explicit(&s->seq, seq, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    *(volatile uint32_t *)&s->size = (uint32_t)size;
    *(volatile uint64_t *)&s->time = time;
    copy_in(s->data, data, size);
    atomic_store_explicit(&s->seq, seq + 1, memory_order_release);
    uint64_t cursor;
    if (!taken(p, &cursor))
        return QUEUE_BROKEN;
    if (outstanding(p->state_at[key], cursor))
        return QUEUE_OK; // its entry will find the new value
    struct entry e = {.kind = QUEUE_STATE, .key = (uint16_t)key, .time = time};
    if (!put(p, &e, nullptr, ring_peer))
        return QUEUE_BROKEN;
    p->state_at[key] = p->ring.mine;
    return QUEUE_OK;
}

// A consistent copy of a state slot, or false if it is being written: its
// writer then sees that the entry was taken and puts another.
static bool read_state(struct queue_consumer *c, unsigned key, struct queue_event *out)
{
    struct state *s = (struct state *)(void *)(c->area + STATES_AT) + key;
    for (int tries = 0; tries < 4; tries++) {
        uint32_t seq = atomic_load_explicit(&s->seq, memory_order_acquire);
        if (seq & 1)
            continue;
        out->size = *(volatile uint32_t *)&s->size;
        out->time = *(volatile uint64_t *)&s->time;
        if (out->size > QUEUE_STATE_MAX)
            return false;
        copy_out(out->data, s->data, out->size);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&s->seq, memory_order_relaxed) == seq)
            return true;
    }
    return false;
}

bool queue_next(struct queue_consumer *c, struct queue_event *out)
{
    // A ring's worth of entries at most: one for a state being written is
    // passed over, and a peer can put those as fast as they are taken.
    for (unsigned passed = 0; passed < QUEUE_SLOTS; passed++) {
        const uint8_t *slot = ring_consume(&c->ring);
        if (!slot)
            return false;
        struct entry e;
        copy_out(&e, slot, sizeof e);
        bool good = false, peer;
        if (e.kind == QUEUE_EDGE && e.blob <= QUEUE_BLOBS &&
            e.size <= (e.blob ? QUEUE_EVENT_MAX : INLINE)) {
            // Taken before the entry goes: the producer then reuses the blob.
            copy_out(out->data,
                     e.blob ? c->area + BLOBS_AT + (e.blob - 1) * QUEUE_EVENT_MAX : slot + sizeof e,
                     e.size);
            out->size = e.size;
            out->time = e.time;
            good = true;
        }
        ring_release(&c->ring, &peer);
        if (e.kind == QUEUE_LOST) {
            out->size = 0;
            out->time = e.time;
            good = true;
        } else if (e.kind == QUEUE_STATE && e.key < QUEUE_STATES) {
            if (!read_state(c, e.key, out))
                continue;
            good = true;
        } else if (!good) {
            c->ring.broken = true; // no honest producer writes this
            return false;
        }
        out->kind = (enum queue_kind)e.kind;
        out->key = e.key;
        return good;
    }
    return false;
}

bool queue_wait_begin(struct queue_consumer *c)
{
    return ring_wait_begin(&c->ring);
}

void queue_wait_end(struct queue_consumer *c)
{
    ring_wait_end(&c->ring);
}

// ---- backlog ----

static void backlog_put(struct queue_backlog *b, uint16_t kind, unsigned key, const void *data,
                        size_t size, uint64_t time)
{
    unsigned i = b->count++;
    b->entry[i].kind = kind;
    b->entry[i].key = (uint16_t)key;
    b->entry[i].size = (uint32_t)size;
    b->entry[i].time = time;
    if (size)
        memcpy(b->entry[i].data, data, size);
}

enum queue_status queue_backlog_post_edge(struct queue_backlog *b, const void *data, size_t size,
                                          uint64_t time)
{
    if (size > QUEUE_EVENT_MAX)
        return QUEUE_TOO_BIG;
    if (b->lost)
        return QUEUE_DROPPED;
    // The last entries are kept for LOST and for state keys not yet held.
    if (b->count >= QUEUE_BACKLOG - QUEUE_STATES - 1) {
        b->lost = true;
        backlog_put(b, QUEUE_LOST, 0, nullptr, 0, time);
        return QUEUE_DROPPED;
    }
    backlog_put(b, QUEUE_EDGE, 0, data, size, time);
    return QUEUE_OK;
}

enum queue_status queue_backlog_post_state(struct queue_backlog *b, unsigned key, const void *data,
                                           size_t size, uint64_t time)
{
    if (size > QUEUE_STATE_MAX || key >= QUEUE_STATES)
        return QUEUE_TOO_BIG;
    for (unsigned i = 0; i < b->count; i++) {
        if (b->entry[i].kind != QUEUE_STATE || b->entry[i].key != key)
            continue;
        b->entry[i].size = (uint32_t)size;
        b->entry[i].time = time;
        memcpy(b->entry[i].data, data, size);
        return QUEUE_OK;
    }
    if (b->count == QUEUE_BACKLOG)
        return QUEUE_DROPPED;
    backlog_put(b, QUEUE_STATE, key, data, size, time);
    return QUEUE_OK;
}

void queue_backlog_flush(struct queue_backlog *b, struct queue_producer *p, bool *ring_peer)
{
    *ring_peer = false;
    for (unsigned i = 0; i < b->count; i++) {
        bool peer = false;
        if (b->entry[i].kind == QUEUE_STATE) {
            queue_post_state(p, b->entry[i].key, b->entry[i].data, b->entry[i].size,
                             b->entry[i].time, &peer);
        } else if (b->entry[i].kind == QUEUE_EDGE) {
            queue_post_edge(p, b->entry[i].data, b->entry[i].size, b->entry[i].time, &peer);
        } else {
            uint64_t cursor;
            if (taken(p, &cursor))
                lose(p, cursor, b->entry[i].time, &peer);
        }
        *ring_peer = *ring_peer || peer;
    }
    b->count = 0;
    b->lost = false;
}
