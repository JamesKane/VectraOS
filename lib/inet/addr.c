// SPDX-License-Identifier: BSD-2-Clause
// Addresses as text (RFC 4291 §2.2, RFC 5952).
#include <inet/addr.h>
#include <rt/format.h>

size_t inet_addr_format(char out[static INET_ADDR_TEXT], const struct inet_addr *a)
{
    size_t n = 0;
    if (inet_addr_is_v4(a)) {
        n = vx_snprintf(out, INET_ADDR_TEXT, "%u.%u.%u.%u", a->b[12], a->b[13], a->b[14], a->b[15]);
        out[n] = '\0';
        return n;
    }
    unsigned group[8];
    for (unsigned i = 0; i < 8; i++)
        group[i] = (unsigned)a->b[2 * i] << 8 | a->b[2 * i + 1];
    // The longest run of two zero groups or more, the first of equals, is "::".
    unsigned best = 8, best_length = 1;
    for (unsigned i = 0; i < 8; i++) {
        unsigned k = i;
        while (k < 8 && !group[k])
            k++;
        if (k - i > best_length)
            best = i, best_length = k - i;
    }
    for (unsigned i = 0; i < 8; i++) {
        if (i == best) {
            out[n++] = ':';
            out[n++] = ':';
            i += best_length - 1;
            continue;
        }
        if (i && out[n - 1] != ':')
            out[n++] = ':';
        n += vx_snprintf(out + n, INET_ADDR_TEXT - n, "%x", group[i]);
    }
    out[n] = '\0';
    return n;
}

static bool parse_v4(const char *s, size_t length, uint8_t out[4])
{
    size_t at = 0;
    for (unsigned part = 0; part < 4; part++) {
        unsigned v = 0, digits = 0;
        while (at < length && s[at] >= '0' && s[at] <= '9' && digits < 3)
            v = v * 10 + (unsigned)(s[at++] - '0'), digits++;
        if (!digits || v > 255)
            return false;
        out[part] = (uint8_t)v;
        if (part < 3 && (at >= length || s[at++] != '.'))
            return false;
    }
    return at == length;
}

static int hex(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    return c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
}

bool inet_addr_parse(const char *s, size_t length, struct inet_addr *out)
{
    bool colon = false;
    for (size_t i = 0; i < length; i++)
        colon |= s[i] == ':';
    if (!colon) {
        uint8_t v4[4];
        if (!parse_v4(s, length, v4))
            return false;
        *out =
            inet_v4((uint32_t)v4[0] << 24 | (uint32_t)v4[1] << 16 | (uint32_t)v4[2] << 8 | v4[3]);
        return true;
    }
    uint8_t bytes[16] = {0};
    size_t at = 0, n = 0;
    int gap = -1; // where "::" was, in bytes
    if (length >= 2 && s[0] == ':' && s[1] == ':')
        gap = 0, at = 2;
    while (at < length) {
        unsigned v = 0, digits = 0;
        size_t start = at;
        while (at < length && hex(s[at]) >= 0 && digits < 4)
            v = v << 4 | (unsigned)hex(s[at++]), digits++;
        if (at < length && s[at] == '.') { // the last 4 bytes, dotted
            if (n > 12 || !parse_v4(s + start, length - start, bytes + n))
                return false;
            n += 4;
            break;
        }
        if (!digits || n > 14)
            return false;
        bytes[n++] = (uint8_t)(v >> 8);
        bytes[n++] = (uint8_t)v;
        if (at == length)
            break;
        if (s[at++] != ':')
            return false;
        if (at < length && s[at] == ':') {
            if (gap >= 0)
                return false;
            gap = (int)n;
            at++;
        } else if (at == length) {
            return false; // ends in one ':'
        }
    }
    if (gap < 0) {
        if (n != 16)
            return false;
    } else {
        if (n > 14)
            return false;
        size_t tail = n - (size_t)gap;
        memmove(bytes + 16 - tail, bytes + gap, tail);
        memset(bytes + gap, 0, 16 - n);
    }
    memcpy(out->b, bytes, 16);
    return true;
}
