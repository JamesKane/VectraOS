// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/panicrec.h>
#include <rt/string.h>
#include <stdatomic.h>

uint32_t kbase_crc32c(const void *data, size_t n)
{
    const uint8_t *p = data;
    uint32_t c = UINT32_MAX;
    while (n--) {
        c ^= *p++;
        for (int i = 0; i < 8; i++)
            c = c >> 1 ^ (0x82F63B78u & -(c & 1));
    }
    return ~c;
}

#define COVERED offsetof(struct panic_header, sequence)

void panicrec_begin(struct panic_writer *w, void *base, size_t cap)
{
    *w = (struct panic_writer){base, cap, sizeof(struct panic_header)};
    memset(base, 0, sizeof(struct panic_header)); // no magic while writing
}

void panicrec_section(struct panic_writer *w, uint32_t tag, const void *data, size_t n)
{
    if (w->used + sizeof(struct panic_section) + 8 > w->cap)
        return;
    size_t room = w->cap - w->used - sizeof(struct panic_section);
    struct panic_section s = {tag, (uint32_t)(n < room ? n : room / 8 * 8)};
    memcpy(w->base + w->used, &s, sizeof s);
    memcpy(w->base + w->used + sizeof s, data, s.length);
    size_t padded = (s.length + 7u) & ~(size_t)7;
    memset(w->base + w->used + sizeof s + s.length, 0, padded - s.length);
    w->used += sizeof s + padded;
}

void panicrec_end(struct panic_writer *w, const struct panic_header *h)
{
    struct panic_header *out = (struct panic_header *)w->base, copy = *h;
    copy.magic = 0;
    copy.version = PANIC_VERSION;
    copy.state = PANIC_FRESH;
    copy.length = (uint32_t)w->used;
    *out = copy;
    out->crc = kbase_crc32c(w->base + COVERED, w->used - COVERED);
    atomic_thread_fence(memory_order_seq_cst);
    out->magic = PANIC_MAGIC;
}

bool panicrec_valid(const void *base, size_t cap)
{
    struct panic_header h;
    if (cap < sizeof h)
        return false;
    memcpy(&h, base, sizeof h);
    return h.magic == PANIC_MAGIC && h.version == PANIC_VERSION &&
           (h.state == PANIC_FRESH || h.state == PANIC_SHOWN) && h.length >= sizeof h &&
           h.length <= cap &&
           h.crc == kbase_crc32c((const uint8_t *)base + COVERED, h.length - COVERED);
}

const void *panicrec_next(const void *base, size_t *at, struct panic_section *out)
{
    struct panic_header h;
    memcpy(&h, base, sizeof h);
    size_t from = *at ? *at : sizeof h;
    if (from + sizeof *out > h.length)
        return nullptr;
    memcpy(out, (const uint8_t *)base + from, sizeof *out);
    if (out->length > h.length - from - sizeof *out)
        return nullptr;
    *at = from + sizeof *out + ((out->length + 7u) & ~(size_t)7);
    return (const uint8_t *)base + from + sizeof *out;
}
