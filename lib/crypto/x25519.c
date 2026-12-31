// SPDX-License-Identifier: BSD-2-Clause
// X25519, RFC 7748: the Montgomery ladder over the field of 2^255 - 19, in five
// limbs of 51 bits.
#include <crypto/crypto.h>

typedef unsigned __int128 u128;

// Limbs may run over 51 bits between operations: a product or a square leaves
// them below 2^52, a sum or a difference below 2^54, which mul accepts.
struct fe {
    uint64_t v[5];
};

#define MASK ((UINT64_C(1) << 51) - 1)

static uint64_t load64(const uint8_t *p)
{
    uint64_t x = 0;
    for (int i = 7; i >= 0; i--)
        x = x << 8 | p[i];
    return x;
}

// The top bit is ignored, and a value of p or more stands for itself mod p.
static void decode(struct fe *r, const uint8_t s[CRYPTO_KEY])
{
    r->v[0] = load64(s) & MASK;
    r->v[1] = load64(s + 6) >> 3 & MASK;
    r->v[2] = load64(s + 12) >> 6 & MASK;
    r->v[3] = load64(s + 19) >> 1 & MASK;
    r->v[4] = load64(s + 24) >> 12 & MASK;
}

static void carry(struct fe *r)
{
    for (int i = 0; i < 4; i++) {
        r->v[i + 1] += r->v[i] >> 51;
        r->v[i] &= MASK;
    }
    r->v[0] += 19 * (r->v[4] >> 51);
    r->v[4] &= MASK;
}

// The one value below p.
static void encode(uint8_t s[CRYPTO_KEY], const struct fe *a)
{
    struct fe t = *a;
    carry(&t);
    carry(&t);
    // Now below 2^255 + a little. q is 1 when the value is p or more, which is
    // when adding 19 carries out of bit 255.
    uint64_t q = (t.v[0] + 19) >> 51;
    for (int i = 1; i < 5; i++)
        q = (t.v[i] + q) >> 51;
    t.v[0] += 19 * q;
    for (int i = 0; i < 4; i++) {
        t.v[i + 1] += t.v[i] >> 51;
        t.v[i] &= MASK;
    }
    t.v[4] &= MASK; // drops 2^255: with the 19 above, p has been taken off

    uint64_t w[4] = {
        t.v[0] | t.v[1] << 51,
        t.v[1] >> 13 | t.v[2] << 38,
        t.v[2] >> 26 | t.v[3] << 25,
        t.v[3] >> 39 | t.v[4] << 12,
    };
    for (int i = 0; i < CRYPTO_KEY; i++)
        s[i] = (uint8_t)(w[i / 8] >> 8 * (i % 8));
    crypto_wipe(&t, sizeof t);
    crypto_wipe(w, sizeof w);
}

static void add(struct fe *r, const struct fe *a, const struct fe *b)
{
    for (int i = 0; i < 5; i++)
        r->v[i] = a->v[i] + b->v[i];
}

// a - b, with 2p added so that no limb goes below zero. b must be carried.
static void sub(struct fe *r, const struct fe *a, const struct fe *b)
{
    r->v[0] = a->v[0] + 2 * (MASK - 18) - b->v[0];
    for (int i = 1; i < 5; i++)
        r->v[i] = a->v[i] + 2 * MASK - b->v[i];
}

// Folds five 128-bit column sums into carried limbs.
static void reduce(struct fe *r, u128 t[5])
{
    for (int i = 0; i < 4; i++) {
        t[i + 1] += (uint64_t)(t[i] >> 51);
        r->v[i] = (uint64_t)t[i] & MASK;
    }
    r->v[4] = (uint64_t)t[4] & MASK;
    u128 low = (u128)(uint64_t)(t[4] >> 51) * 19 + r->v[0];
    r->v[0] = (uint64_t)low & MASK;
    r->v[1] += (uint64_t)(low >> 51);
}

static void mul(struct fe *r, const struct fe *a, const struct fe *b)
{
    const uint64_t *x = a->v, *y = b->v;
    uint64_t y19[5];
    for (int i = 1; i < 5; i++)
        y19[i] = 19 * y[i];
    u128 t[5];
    t[0] = (u128)x[0] * y[0] + (u128)x[1] * y19[4] + (u128)x[2] * y19[3] + (u128)x[3] * y19[2] +
           (u128)x[4] * y19[1];
    t[1] = (u128)x[0] * y[1] + (u128)x[1] * y[0] + (u128)x[2] * y19[4] + (u128)x[3] * y19[3] +
           (u128)x[4] * y19[2];
    t[2] = (u128)x[0] * y[2] + (u128)x[1] * y[1] + (u128)x[2] * y[0] + (u128)x[3] * y19[4] +
           (u128)x[4] * y19[3];
    t[3] = (u128)x[0] * y[3] + (u128)x[1] * y[2] + (u128)x[2] * y[1] + (u128)x[3] * y[0] +
           (u128)x[4] * y19[4];
    t[4] = (u128)x[0] * y[4] + (u128)x[1] * y[3] + (u128)x[2] * y[2] + (u128)x[3] * y[1] +
           (u128)x[4] * y[0];
    reduce(r, t);
}

// z^(p - 2), which is 1/z, and 0 for 0. The exponent, 2^255 - 21, is public: all
// ones but for bits 2 and 4.
static void invert(struct fe *r, const struct fe *z)
{
    struct fe x = {{1}};
    for (int i = 254; i >= 0; i--) {
        mul(&x, &x, &x);
        if (i != 2 && i != 4)
            mul(&x, &x, z);
    }
    *r = x;
    crypto_wipe(&x, sizeof x);
}

// Swaps when swap is 1.
static void cswap(struct fe *a, struct fe *b, uint64_t swap)
{
    uint64_t mask = 0 - swap;
    // The compiler may not learn that the mask is one of two values.
    __asm__ volatile("" : "+r"(mask));
    for (int i = 0; i < 5; i++) {
        uint64_t t = mask & (a->v[i] ^ b->v[i]);
        a->v[i] ^= t;
        b->v[i] ^= t;
    }
}

static void ladder(uint8_t out[CRYPTO_KEY], const uint8_t scalar[CRYPTO_KEY],
                   const uint8_t point[CRYPTO_KEY])
{
    uint8_t k[CRYPTO_KEY];
    for (int i = 0; i < CRYPTO_KEY; i++)
        k[i] = scalar[i];
    k[0] &= 248;
    k[31] &= 127;
    k[31] |= 64;

    static const struct fe a24 = {{121665}};
    struct {
        struct fe x1, x2, z2, x3, z3, a, aa, b, bb, e, c, d, da, cb;
    } s = {.x2 = {{1}}, .z3 = {{1}}};
    decode(&s.x1, point);
    s.x3 = s.x1;

    uint64_t swap = 0;
    for (int t = 254; t >= 0; t--) {
        uint64_t bit = k[t / 8] >> (t % 8) & 1;
        swap ^= bit;
        cswap(&s.x2, &s.x3, swap);
        cswap(&s.z2, &s.z3, swap);
        swap = bit;

        add(&s.a, &s.x2, &s.z2);
        mul(&s.aa, &s.a, &s.a);
        sub(&s.b, &s.x2, &s.z2);
        mul(&s.bb, &s.b, &s.b);
        sub(&s.e, &s.aa, &s.bb);
        add(&s.c, &s.x3, &s.z3);
        sub(&s.d, &s.x3, &s.z3);
        mul(&s.da, &s.d, &s.a);
        mul(&s.cb, &s.c, &s.b);
        add(&s.x3, &s.da, &s.cb);
        mul(&s.x3, &s.x3, &s.x3);
        sub(&s.z3, &s.da, &s.cb);
        mul(&s.z3, &s.z3, &s.z3);
        mul(&s.z3, &s.z3, &s.x1);
        mul(&s.x2, &s.aa, &s.bb);
        mul(&s.z2, &a24, &s.e);
        add(&s.z2, &s.z2, &s.aa);
        mul(&s.z2, &s.z2, &s.e);
    }
    cswap(&s.x2, &s.x3, swap);
    cswap(&s.z2, &s.z3, swap);

    invert(&s.z2, &s.z2);
    mul(&s.x2, &s.x2, &s.z2);
    encode(out, &s.x2);
    crypto_wipe(&s, sizeof s);
    crypto_wipe(k, sizeof k);
}

void crypto_x25519_public(uint8_t public_key[CRYPTO_KEY], const uint8_t private_key[CRYPTO_KEY])
{
    static const uint8_t base[CRYPTO_KEY] = {9};
    ladder(public_key, private_key, base);
}

bool crypto_x25519(uint8_t shared[CRYPTO_KEY], const uint8_t private_key[CRYPTO_KEY],
                   const uint8_t public_key[CRYPTO_KEY])
{
    static const uint8_t zero[CRYPTO_KEY];
    ladder(shared, private_key, public_key);
    return !crypto_equal(shared, zero, CRYPTO_KEY);
}
