// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <trace/trace.h>

#define HEADER 4096
#define RING_MAGIC_WORD 0x676E6972 // "ring"
#define SLOT (8 + sizeof(struct trace_record))
#define SLOTS_MAX (1u << 20)

static struct ring_shape shape_of(uint32_t slots)
{
    return (struct ring_shape){
        .flags = RING_OVERWRITE, .slot_size = SLOT, .slot_count = slots, .format = TRACE_FORMAT};
}

static uint64_t ring_size_of(uint32_t slots)
{
    struct ring_shape s = shape_of(slots);
    if (slots > SLOTS_MAX || !ring_shape_valid(&s))
        return 0;
    return (sizeof(struct trace_ring) + ring_bytes(&s) + 127) & ~(uint64_t)127;
}

static uint64_t page_up(uint64_t x)
{
    return (x + HEADER - 1) & ~(uint64_t)(HEADER - 1);
}

size_t trace_region_bytes(uint32_t rings, uint32_t slots, size_t strings)
{
    uint64_t size = ring_size_of(slots);
    if (!size || !rings || rings > TRACE_RINGS_MAX || strings > UINT32_MAX / 2)
        return 0;
    return HEADER + page_up(strings) + rings * size;
}

static struct trace_header *header(const struct trace_region *r)
{
    return (struct trace_header *)(void *)r->base;
}

static struct trace_ring *ring_at(const struct trace_region *r, uint32_t i)
{
    return (struct trace_ring *)(void *)(r->base + r->rings_off + (uint64_t)i * r->ring_size);
}

bool trace_region_create(struct trace_region *r, void *base, size_t size, uint32_t rings,
                         uint32_t slots, size_t strings, uint64_t counter_hz, uint64_t pid)
{
    size_t need = trace_region_bytes(rings, slots, strings);
    if (!need || need > size || (uintptr_t)base % 8)
        return false;
    *r = (struct trace_region){.base = base,
                               .ring_count = rings,
                               .ring_size = (uint32_t)ring_size_of(slots),
                               .slot_count = slots,
                               .strings_off = HEADER,
                               .strings_size = page_up(strings),
                               .rings_off = HEADER + page_up(strings),
                               .counter_hz = counter_hz};
    struct trace_header *h = header(r);
    h->magic = TRACE_MAGIC;
    h->version = TRACE_VERSION;
    h->counter_hz = counter_hz;
    h->start = trace_ticks();
    h->pid = pid;
    h->ring_count = rings;
    h->ring_size = r->ring_size;
    h->strings_off = r->strings_off;
    h->strings_size = r->strings_size;
    h->rings_off = r->rings_off;
    h->slot_count = slots;
    struct ring_shape s = shape_of(slots);
    for (uint32_t i = 0; i < rings; i++) {
        struct trace_ring *t = ring_at(r, i);
        t->counter_hz = counter_hz;
        t->cpu = UINT32_MAX;
        t->magic = RING_MAGIC_WORD;
        ring_create(t + 1, &s);
    }
    return true;
}

bool trace_region_open(struct trace_region *r, void *base, size_t size)
{
    if (size < HEADER || (uintptr_t)base % 8)
        return false;
    const struct trace_header *h = base;
    // Each field read once: the program may be writing them.
    struct trace_region got = {.base = base,
                               .ring_count = h->ring_count,
                               .ring_size = h->ring_size,
                               .slot_count = h->slot_count,
                               .strings_off = h->strings_off,
                               .strings_size = h->strings_size,
                               .rings_off = h->rings_off,
                               .counter_hz = h->counter_hz};
    if (h->magic != TRACE_MAGIC || h->version != TRACE_VERSION || !got.ring_count ||
        got.ring_count > TRACE_RINGS_MAX || got.ring_size != ring_size_of(got.slot_count) ||
        !got.ring_size || got.strings_off != HEADER || got.strings_size > size - HEADER ||
        got.rings_off != HEADER + got.strings_size || got.rings_off % HEADER ||
        (uint64_t)got.ring_count * got.ring_size > size - got.rings_off)
        return false;
    *r = got;
    return true;
}

void trace_region_categories(struct trace_region *r, uint32_t categories)
{
    atomic_store(&header(r)->categories, categories);
}

bool trace_thread_begin(struct trace_thread *t, struct trace_region *r, uint64_t id)
{
    *t = (struct trace_thread){};
    struct ring_shape s = shape_of(r->slot_count);
    for (uint32_t i = 0; id && i < r->ring_count; i++) {
        struct trace_ring *ring = ring_at(r, i);
        uint64_t free = 0;
        if (!atomic_compare_exchange_strong(&ring->owner, &free, id))
            continue;
        if (!ring_attach(&t->ring, ring + 1, r->ring_size - sizeof *ring, &s, RING_PRODUCER)) {
            atomic_store(&ring->owner, 0);
            continue;
        }
        ring->tid = (uint32_t)id;
        t->region = r;
        t->index = i;
        t->tid = (uint32_t)id;
        atomic_fetch_add(&header(r)->rings_claimed, 1);
        return true;
    }
    atomic_fetch_add(&header(r)->refused, 1);
    return false;
}

void trace_thread_end(struct trace_thread *t)
{
    if (!t->region)
        return;
    atomic_fetch_sub(&header(t->region)->rings_claimed, 1);
    atomic_store_explicit(&ring_at(t->region, t->index)->owner, 0, memory_order_release);
    t->region = nullptr;
}

// A string is its length in four bytes and its bytes, padded to four.
uint32_t trace_intern(struct trace_region *r, const char *name, size_t length)
{
    if (!length || length > 255)
        return 0;
    uint64_t take = 4 + ((length + 3) & ~(size_t)3);
    struct trace_header *h = header(r);
    uint64_t at = atomic_load(&h->strings_used);
    do {
        if (at % 4 || at > r->strings_size || take > r->strings_size - at)
            return 0;
    } while (!atomic_compare_exchange_weak(&h->strings_used, &at, at + take));
    uint8_t *to = r->base + r->strings_off + at;
    memcpy(to + 4, name, length);
    atomic_store_explicit((_Atomic uint32_t *)(void *)to, (uint32_t)length, memory_order_release);
    return (uint32_t)at + 1;
}

size_t trace_name(const struct trace_region *r, uint32_t id, char *out, size_t max)
{
    uint64_t at = (uint64_t)id - 1;
    if (!id || at % 4 || at + 4 > r->strings_size)
        return 0;
    const uint8_t *from = r->base + r->strings_off + at;
    uint32_t length =
        atomic_load_explicit((const _Atomic uint32_t *)(const void *)from, memory_order_acquire);
    if (length > r->strings_size - at - 4 || length > max)
        return 0;
    memcpy(out, from + 4, length);
    return length;
}

void trace_put(struct trace_thread *t, uint64_t time, uint16_t kind, uint64_t a, uint64_t b)
{
    struct trace_record record = {
        .time = time, .kind = kind, .cpu = 0xFFFF, .tid = t->tid, .a = a, .b = b};
    ring_write(&t->ring, &record, sizeof record);
}

void trace_mark(struct trace_thread *t, const char *label)
{
    if (!trace_on(t, TRACE_MARKS))
        return;
    uint64_t words[2] = {0, 0};
    size_t n = 0;
    while (n < sizeof words && label[n])
        n++;
    memcpy(words, label, n);
    trace_put(t, trace_ticks(), TRACE_MARK, words[0], words[1]);
}

bool trace_ring_read(const struct trace_region *r, uint32_t index, struct ring_reader *rd)
{
    if (index >= r->ring_count)
        return false;
    struct trace_ring *ring = ring_at(r, index);
    struct ring_shape s = shape_of(r->slot_count);
    return ring->magic == RING_MAGIC_WORD &&
           ring_reader_attach(rd, ring + 1, r->ring_size - sizeof *ring, &s);
}
