// SPDX-License-Identifier: BSD-2-Clause
// Records and the bodies of request, reply and exit (M05-1 §3.1).
#include <gatewire/gatewire.h>
#include <rt/string.h>

static bool allowed(enum gw_side from, unsigned type, size_t n)
{
    if (n > GW_BODY_MAX)
        return false;
    switch (type) {
    case GW_REQUEST:
        return from == GW_HOST && n > 0 && n <= GW_REQUEST_MAX;
    case GW_REPLY:
        return from == GW_NODE && n >= GW_STATUS;
    case GW_DATA:
        return true;
    case GW_EXIT:
        return from == GW_NODE && n == GW_STATUS;
    case GW_END:
    case GW_PING:
    case GW_PONG:
        return n == 0;
    default:
        return false;
    }
}

size_t gw_record_seal(struct noise_cipher *c, enum gw_side from, enum gw_type type,
                      const void *body, size_t n, uint8_t *out, size_t capacity)
{
    if (!allowed(from, type, n) || capacity < GW_PREFIX + 1 + n + CRYPTO_TAG ||
        c->n >= GW_RECORDS_MAX)
        return 0;
    uint8_t *plain = out + GW_PREFIX;
    plain[0] = type;
    if (n)
        memmove(plain + 1, body, n);
    if (!noise_seal(c, plain, plain, n + 1))
        return 0;
    gw_put_prefix(out, 1 + n + CRYPTO_TAG);
    return GW_PREFIX + 1 + n + CRYPTO_TAG;
}

bool gw_record_open(struct noise_cipher *c, enum gw_side from, uint8_t *sealed, size_t length,
                    enum gw_type *type, const uint8_t **body, size_t *body_length)
{
    if (length < GW_SEALED_MIN || length > GW_FRAME_MAX || c->n >= GW_RECORDS_MAX)
        return false;
    if (!noise_open(c, sealed, sealed, length))
        return false;
    size_t n = length - GW_SEALED_MIN;
    if (!allowed(from, sealed[0], n))
        return false;
    *type = (enum gw_type)sealed[0];
    *body = sealed + 1;
    *body_length = n;
    return true;
}

bool gw_request_parse(struct gw_request *r, const uint8_t *body, size_t n)
{
    r->count = 0;
    if (!n || n > GW_REQUEST_MAX || body[n - 1] || !body[0])
        return false;
    unsigned count = 0;
    for (size_t at = 0; at < n; count++) {
        if (count == GW_WORDS_MAX)
            return false;
        r->word[count] = (const char *)body + at;
        while (body[at])
            at++;
        at++;
    }
    r->count = count;
    return true;
}

size_t gw_request_build(uint8_t *out, size_t capacity, const char *const *words, unsigned count)
{
    if (!count || count > GW_WORDS_MAX || !words[0][0])
        return 0;
    size_t at = 0;
    for (unsigned i = 0; i < count; i++) {
        size_t n = strlen(words[i]) + 1;
        if (n > GW_REQUEST_MAX - at || n > capacity - at)
            return 0;
        memcpy(out + at, words[i], n);
        at += n;
    }
    return at;
}

void gw_put_status(uint8_t out[GW_STATUS], uint32_t status)
{
    for (int i = 0; i < GW_STATUS; i++)
        out[i] = (uint8_t)(status >> (24 - 8 * i));
}

uint32_t gw_status(const uint8_t *body)
{
    return (uint32_t)body[0] << 24 | (uint32_t)body[1] << 16 | (uint32_t)body[2] << 8 | body[3];
}

size_t gw_reply_build(uint8_t *out, size_t capacity, uint32_t status, const void *text, size_t n)
{
    if (n > GW_BODY_MAX - GW_STATUS || capacity < GW_STATUS || n > capacity - GW_STATUS)
        return 0;
    gw_put_status(out, status);
    if (n)
        memcpy(out + GW_STATUS, text, n);
    return GW_STATUS + n;
}
