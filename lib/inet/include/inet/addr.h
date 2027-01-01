// SPDX-License-Identifier: BSD-2-Clause
// An address of either family: 16 bytes in network order, IPv4 as ::ffff:a.b.c.d
// (RFC 4291 §2.5.5.2). All zero is no address, or any address. No I/O.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <rt/string.h>

#define INET_ADDR_TEXT 46 // the longest text form, with its NUL

struct inet_addr {
    uint8_t b[16];
};

static inline bool inet_addr_eq(const struct inet_addr *a, const struct inet_addr *b)
{
    return !memcmp(a->b, b->b, 16);
}

static inline bool inet_addr_any(const struct inet_addr *a)
{
    static const uint8_t zero[16];
    return !memcmp(a->b, zero, 16);
}

static inline bool inet_addr_is_v4(const struct inet_addr *a)
{
    static const uint8_t prefix[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
    return !memcmp(a->b, prefix, 12);
}

// Host order in and out.
static inline struct inet_addr inet_v4(uint32_t v)
{
    struct inet_addr a = {{[10] = 0xff,
                           [11] = 0xff,
                           [12] = (uint8_t)(v >> 24),
                           [13] = (uint8_t)(v >> 16),
                           [14] = (uint8_t)(v >> 8),
                           [15] = (uint8_t)v}};
    return a;
}

static inline uint32_t inet_addr_v4(const struct inet_addr *a)
{
    return (uint32_t)a->b[12] << 24 | (uint32_t)a->b[13] << 16 | (uint32_t)a->b[14] << 8 | a->b[15];
}

static inline bool inet_addr_multicast(const struct inet_addr *a)
{
    return inet_addr_is_v4(a) ? a->b[12] >> 4 == 0xe : a->b[0] == 0xff;
}

static inline bool inet_addr_linklocal(const struct inet_addr *a)
{
    return a->b[0] == 0xfe && (a->b[1] & 0xc0) == 0x80;
}

// 127.0.0.0/8 or ::1.
static inline bool inet_addr_loopback(const struct inet_addr *a)
{
    static const uint8_t one[16] = {[15] = 1};
    return inet_addr_is_v4(a) ? a->b[12] == 127 : !memcmp(a->b, one, 16);
}

// The text of an address: dotted quad, or RFC 5952's form. out is INET_ADDR_TEXT
// bytes; returns the length, without the NUL.
size_t inet_addr_format(char out[static INET_ADDR_TEXT], const struct inet_addr *a);
// All of text[0..length) is one address. No zone ("%x") and no brackets.
bool inet_addr_parse(const char *text, size_t length, struct inet_addr *out);
