// SPDX-License-Identifier: BSD-2-Clause
// Whole sessions against a second implementation (test_vectors.h), then what
// must fail.
#include <rt/test.h>
#include <string.h>
#include <noise/noise.h>
#include "test_published.h"

#define COUNT(a) (sizeof(a) / sizeof *(a))
#define BIG 512

static int nibble(char c)
{
    return c <= '9' ? c - '0' : (c | 32) - 'a' + 10;
}

static size_t hex(uint8_t *out, const char *s)
{
    size_t n = 0;
    for (; s[0] && s[1]; s += 2)
        out[n++] = (uint8_t)(nibble(s[0]) << 4 | nibble(s[1]));
    return n;
}

static void test_vectors(void)
{
    for (size_t k = 0; k <= COUNT(sessions); k++) {
        const struct session *v = k < COUNT(sessions) ? &sessions[k] : &published;
        uint8_t prologue[BIG], is[32], ie[32], rs[32], re[32], rs_public[32], is_public[32];
        size_t p = hex(prologue, v->prologue);
        hex(is, v->init_static);
        hex(ie, v->init_ephemeral);
        hex(rs, v->resp_static);
        hex(re, v->resp_ephemeral);
        crypto_x25519_public(rs_public, rs);
        crypto_x25519_public(is_public, is);

        struct noise i, r;
        struct noise_transport ti, tr;
        noise_initiator(&i, prologue, p, is, rs_public);
        noise_responder(&r, prologue, p, rs);
        for (unsigned m = 0; m < v->messages; m++) {
            uint8_t payload[BIG], expected[BIG], message[BIG], got[BIG];
            size_t n = hex(payload, v->payload[m]);
            size_t length = hex(expected, v->message[m]), out = 0;
            if (m == 0) {
                CHECK(length == n + NOISE_MESSAGE1);
                CHECK(noise_write1(&i, ie, payload, n, message));
                CHECK(!noise_remote_static(&r));
                CHECK(noise_read1(&r, expected, length, got, sizeof got, &out));
                const uint8_t *who = noise_remote_static(&r);
                CHECK(who && !memcmp(who, is_public, 32));
            } else if (m == 1) {
                CHECK(length == n + NOISE_MESSAGE2);
                CHECK(noise_write2(&r, re, payload, n, message));
                CHECK(noise_read2(&i, expected, length, got, sizeof got, &out));
                CHECK(noise_split(&i, &ti));
                CHECK(noise_split(&r, &tr));
                uint8_t h[32];
                hex(h, v->hash);
                CHECK(!memcmp(ti.hash, h, 32) && !memcmp(tr.hash, h, 32));
                CHECK(!memcmp(ti.send.key, tr.receive.key, 32));
                CHECK(!memcmp(tr.send.key, ti.receive.key, 32));
            } else {
                struct noise_transport *from = m % 2 ? &tr : &ti, *to = m % 2 ? &ti : &tr;
                CHECK(length == n + CRYPTO_TAG);
                CHECK(noise_seal(&from->send, message, payload, n));
                CHECK(noise_open(&to->receive, got, expected, length));
                out = n;
            }
            CHECK(!memcmp(message, expected, length));
            CHECK(out == n && !memcmp(got, payload, n));
        }
    }
}

// One handshake with M05-1's shape: fixed keys and empty payloads.
// Clamping drops the low three bits, so keys differ above them.
static const uint8_t init_static[32] = {8}, resp_static[32] = {16}, init_e[32] = {24},
                     resp_e[32] = {32};
static const char prologue[] = "vectra gate 1";

static void begin(struct noise *i, struct noise *r)
{
    uint8_t public_key[32];
    crypto_x25519_public(public_key, resp_static);
    noise_initiator(i, prologue, sizeof prologue - 1, init_static, public_key);
    noise_responder(r, prologue, sizeof prologue - 1, resp_static);
}

static bool read1(struct noise *r, const uint8_t *message, size_t length)
{
    size_t n;
    return noise_read1(r, message, length, nullptr, 0, &n);
}

static bool read2(struct noise *i, const uint8_t *message, size_t length)
{
    size_t n;
    return noise_read2(i, message, length, nullptr, 0, &n);
}

// Every byte flipped and every length cut or stretched, in both messages.
static void test_damage(void)
{
    struct noise i, r, i0, r0;
    uint8_t one[NOISE_MESSAGE1 + 1] = {}, two[NOISE_MESSAGE2 + 1] = {};
    begin(&i, &r);
    CHECK(noise_write1(&i, init_e, nullptr, 0, one));
    r0 = r;
    CHECK(read1(&r, one, NOISE_MESSAGE1));
    CHECK(noise_write2(&r, resp_e, nullptr, 0, two));
    i0 = i;

    for (size_t at = 0; at < NOISE_MESSAGE1; at++) {
        for (int bit = 0; bit < 8; bit++) {
            // The top bit of the ephemeral key's last byte is no part of the
            // coordinate, but the hash takes it in, so it too must fail.
            one[at] ^= (uint8_t)(1 << bit);
            r = r0;
            CHECK(!read1(&r, one, NOISE_MESSAGE1));
            CHECK(r.state == NOISE_DEAD && !noise_remote_static(&r));
            one[at] ^= (uint8_t)(1 << bit);
        }
    }
    for (size_t at = 0; at < NOISE_MESSAGE2; at++) {
        for (int bit = 0; bit < 8; bit++) {
            two[at] ^= (uint8_t)(1 << bit);
            i = i0;
            CHECK(!read2(&i, two, NOISE_MESSAGE2));
            CHECK(i.state == NOISE_DEAD);
            two[at] ^= (uint8_t)(1 << bit);
        }
    }
    for (size_t length = 0; length <= NOISE_MESSAGE1 + 1; length++) {
        r = r0;
        CHECK(read1(&r, one, length) == (length == NOISE_MESSAGE1));
    }
    for (size_t length = 0; length <= NOISE_MESSAGE2 + 1; length++) {
        i = i0;
        CHECK(read2(&i, two, length) == (length == NOISE_MESSAGE2));
    }
    // A dead handshake stays dead, whatever it is given.
    struct noise_transport t;
    CHECK(!read2(&i, two, NOISE_MESSAGE2));
    CHECK(!noise_split(&i, &t));
}

static void test_wrong_parties(void)
{
    struct noise i, r;
    uint8_t one[NOISE_MESSAGE1], public_key[32], other[32] = {72, 9};
    // The initiator believes another key is the node's.
    begin(&i, &r);
    crypto_x25519_public(public_key, other);
    noise_initiator(&i, prologue, sizeof prologue - 1, init_static, public_key);
    CHECK(noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(!read1(&r, one, sizeof one));
    // Another prologue.
    begin(&i, &r);
    noise_responder(&r, "vectra gate 2", 13, resp_static);
    CHECK(noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(!read1(&r, one, sizeof one));
}

// A low-order point where a public key belongs gives an all-zero shared secret.
static void test_low_order(void)
{
    struct noise i, r;
    uint8_t zero[32] = {}, one[NOISE_MESSAGE1], junk[NOISE_MESSAGE2] = {};
    noise_initiator(&i, prologue, sizeof prologue - 1, init_static, zero);
    CHECK(!noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(i.state == NOISE_DEAD);

    begin(&i, &r);
    memset(one, 0, sizeof one);
    CHECK(!read1(&r, one, sizeof one));
    begin(&i, &r);
    CHECK(noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(!read2(&i, junk, sizeof junk));
}

// A replayed message 1 is read, but its sender cannot open what follows: the
// node acts on nothing until a record opens (M05-1 §3.1).
static void test_replay(void)
{
    struct noise i, r;
    struct noise_transport ti, first, again;
    uint8_t one[NOISE_MESSAGE1], two[NOISE_MESSAGE2], record[32];
    begin(&i, &r);
    CHECK(noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(read1(&r, one, sizeof one));
    CHECK(noise_write2(&r, resp_e, nullptr, 0, two));
    CHECK(read2(&i, two, sizeof two));
    CHECK(noise_split(&i, &ti) && noise_split(&r, &first));
    CHECK(noise_seal(&ti.send, record, "request", 7));

    static const uint8_t fresh[32] = {40};
    begin(&i, &r);
    CHECK(read1(&r, one, sizeof one));
    CHECK(noise_write2(&r, fresh, nullptr, 0, two));
    CHECK(noise_split(&r, &again));
    uint8_t plain[32];
    CHECK(!noise_open(&again.receive, plain, record, 7 + CRYPTO_TAG));
}

static void test_order(void)
{
    struct noise i, r;
    struct noise_transport t;
    uint8_t one[NOISE_MESSAGE1], two[NOISE_MESSAGE2];
    begin(&i, &r);
    // Each refused, and nothing changed: the handshake then still goes through.
    CHECK(!noise_write2(&i, init_e, nullptr, 0, two));
    CHECK(!read2(&i, two, sizeof two));
    CHECK(!noise_split(&i, &t));
    CHECK(!noise_write1(&r, init_e, nullptr, 0, one));
    CHECK(!noise_write2(&r, resp_e, nullptr, 0, two));
    CHECK(noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(!noise_write1(&i, init_e, nullptr, 0, one));
    CHECK(read1(&r, one, sizeof one));
    CHECK(!read1(&r, one, sizeof one));
    CHECK(noise_write2(&r, resp_e, nullptr, 0, two));
    CHECK(read2(&i, two, sizeof two));
    CHECK(noise_split(&i, &t));
    CHECK(!noise_split(&i, &t));
    noise_wipe(&r);
    CHECK(!noise_split(&r, &t) && !noise_remote_static(&r));
}

static void test_transport(void)
{
    static uint8_t plain[NOISE_MESSAGE_MAX], sealed[NOISE_MESSAGE_MAX];
    struct noise_cipher a = {.key = {7}}, b = {.key = {7}};
    size_t most = NOISE_MESSAGE_MAX - CRYPTO_TAG;
    for (size_t k = 0; k < most; k++)
        plain[k] = (uint8_t)(k * 7);
    CHECK(!noise_seal(&a, sealed, plain, most + 1));
    CHECK(noise_seal(&a, sealed, plain, most));
    CHECK(noise_open(&b, sealed, sealed, most + CRYPTO_TAG));
    CHECK(!memcmp(sealed, plain, most));
    CHECK(a.n == 1 && b.n == 1);

    // A message that does not open uses no nonce; a repeat does not open.
    CHECK(noise_seal(&a, sealed, "hello", 5));
    sealed[0] ^= 1;
    CHECK(!noise_open(&b, plain, sealed, 5 + CRYPTO_TAG));
    sealed[0] ^= 1;
    CHECK(b.n == 1);
    CHECK(noise_open(&b, plain, sealed, 5 + CRYPTO_TAG));
    CHECK(!noise_open(&b, plain, sealed, 5 + CRYPTO_TAG));

    a.n = UINT64_MAX;
    CHECK(!noise_seal(&a, sealed, "x", 1));
    b.n = UINT64_MAX;
    CHECK(!noise_open(&b, plain, sealed, 5 + CRYPTO_TAG));
}

// Messages of random bytes and lengths: nothing is accepted and nothing is read
// or written out of bounds (the sanitizers watch).
static void test_fuzz(void)
{
    struct noise i, r, r0;
    begin(&i, &r);
    r0 = r;
    uint64_t x = UINT64_C(0x9e3779b97f4a7c15);
    for (int round = 0; round < 500; round++) {
        uint8_t message[200], payload[64];
        for (size_t k = 0; k < sizeof message; k++) {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            message[k] = (uint8_t)x;
        }
        size_t length = (size_t)(x % (sizeof message + 1)), n;
        r = r0;
        CHECK(!noise_read1(&r, message, length, payload, sizeof payload, &n));
    }
}

int main(void)
{
    test_vectors();
    test_damage();
    test_wrong_parties();
    test_low_order();
    test_replay();
    test_order();
    test_transport();
    test_fuzz();
    return TEST_RESULT();
}
