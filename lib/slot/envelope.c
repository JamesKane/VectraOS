// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <slot/slot.h>

#include "le.h"

#define MAGIC 0x464E5856 // "VXNF"
#define VERSION 1
#define LENGTH_AT 16
#define CRC_AT 20

static uint32_t envelope_crc(const uint8_t *copy, const void *body, size_t length)
{
    return slot_crc32_more(slot_crc32(copy, CRC_AT), body, length);
}

bool slot_envelope_decode(const uint8_t *copy, size_t n, struct slot_envelope *out)
{
    if (!copy || n < SLOT_ENVELOPE_HEADER)
        return false;
    if (get32(copy) != MAGIC || get16(copy + 4) != VERSION || get16(copy + 6) != 0)
        return false;
    size_t length = get32(copy + LENGTH_AT);
    const uint8_t *body = copy + SLOT_ENVELOPE_HEADER;
    if (length > n - SLOT_ENVELOPE_HEADER ||
        get32(copy + CRC_AT) != envelope_crc(copy, body, length))
        return false;
    *out = (struct slot_envelope){.seq = get64(copy + 8), .body = body, .length = length};
    return true;
}

void slot_envelope_pick(const uint8_t *copy0, size_t n0, const uint8_t *copy1, size_t n1,
                        struct slot_envelope_pair *out)
{
    struct slot_envelope a, b;
    bool have_a = slot_envelope_decode(copy0, n0, &a);
    bool have_b = slot_envelope_decode(copy1, n1, &b);
    bool pick_b = have_b && (!have_a || b.seq > a.seq);
    *out = (struct slot_envelope_pair){.empty = !have_a && !have_b};
    if (!out->empty)
        out->current = pick_b ? b : a;
    out->target = pick_b || !have_a ? 0 : 1;
    out->next_seq = out->current.seq + 1;
}

size_t slot_envelope_encode(uint64_t seq, const void *body, size_t length, uint8_t *out, size_t cap)
{
    if (cap < SLOT_ENVELOPE_HEADER || length > cap - SLOT_ENVELOPE_HEADER || length > UINT32_MAX)
        return 0;
    memset(out, 0, cap);
    put32(out, MAGIC);
    put16(out + 4, VERSION);
    put64(out + 8, seq);
    put32(out + LENGTH_AT, (uint32_t)length);
    if (length)
        memcpy(out + SLOT_ENVELOPE_HEADER, body, length);
    put32(out + CRC_AT, envelope_crc(out, out + SLOT_ENVELOPE_HEADER, length));
    return SLOT_ENVELOPE_HEADER + length;
}
