// SPDX-License-Identifier: BSD-2-Clause
#include <gatewire/gatewire.h>
#include <rt/string.h>

void gw_reader_init(struct gw_reader *r, uint8_t *buffer, size_t capacity)
{
    *r = (struct gw_reader){.buffer = buffer, .capacity = capacity, .min = 1, .max = 0};
}

void gw_reader_limit(struct gw_reader *r, size_t min, size_t max)
{
    r->min = min;
    r->max = max < r->capacity ? max : r->capacity;
}

enum gw_read gw_reader_push(struct gw_reader *r, const uint8_t **data, size_t *n, size_t *length)
{
    if (r->bad)
        return GW_BAD;
    while (r->prefix_have < GW_PREFIX) {
        if (!*n)
            return GW_MORE;
        r->prefix[r->prefix_have++] = *(*data)++;
        --*n;
        if (r->prefix_have == GW_PREFIX) {
            r->length = (size_t)r->prefix[0] << 8 | r->prefix[1];
            r->have = 0;
            if (r->length < r->min || r->length > r->max) {
                r->bad = true;
                return GW_BAD;
            }
        }
    }
    size_t take = r->length - r->have;
    if (take > *n)
        take = *n;
    if (take) {
        memcpy(r->buffer + r->have, *data, take);
        r->have += take;
        *data += take;
        *n -= take;
    }
    if (r->have < r->length)
        return GW_MORE;
    r->prefix_have = 0;
    *length = r->length;
    return GW_MESSAGE;
}

void gw_put_prefix(uint8_t prefix[GW_PREFIX], size_t length)
{
    prefix[0] = (uint8_t)(length >> 8);
    prefix[1] = (uint8_t)length;
}
