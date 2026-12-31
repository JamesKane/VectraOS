// SPDX-License-Identifier: BSD-2-Clause
// ChaCha20, Poly1305 and the AEAD built of them, RFC 8439. Poly1305 is in five
// limbs of 26 bits.
#include <crypto/crypto.h>
#include <rt/string.h>

static uint32_t load32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void store32(uint8_t *p, uint32_t x)
{
    for (int i = 0; i < 4; i++)
        p[i] = (uint8_t)(x >> 8 * i);
}

static void quarter(uint32_t x[16], int a, int b, int c, int d)
{
    x[a] += x[b];
    x[d] = __builtin_rotateleft32(x[d] ^ x[a], 16);
    x[c] += x[d];
    x[b] = __builtin_rotateleft32(x[b] ^ x[c], 12);
    x[a] += x[b];
    x[d] = __builtin_rotateleft32(x[d] ^ x[a], 8);
    x[c] += x[d];
    x[b] = __builtin_rotateleft32(x[b] ^ x[c], 7);
}

static void block(uint8_t out[CRYPTO_CHACHA_BLOCK], const uint32_t state[16])
{
    uint32_t x[16];
    for (int i = 0; i < 16; i++)
        x[i] = state[i];
    for (int round = 0; round < 10; round++) {
        quarter(x, 0, 4, 8, 12);
        quarter(x, 1, 5, 9, 13);
        quarter(x, 2, 6, 10, 14);
        quarter(x, 3, 7, 11, 15);
        quarter(x, 0, 5, 10, 15);
        quarter(x, 1, 6, 11, 12);
        quarter(x, 2, 7, 8, 13);
        quarter(x, 3, 4, 9, 14);
    }
    for (int i = 0; i < 16; i++)
        store32(out + 4 * i, x[i] + state[i]);
    crypto_wipe(x, sizeof x);
}

void crypto_chacha20(uint8_t *out, const uint8_t *in, size_t n, const uint8_t key[CRYPTO_KEY],
                     uint32_t counter, const uint8_t nonce[CRYPTO_NONCE])
{
    uint32_t state[16] = {0x61707865, 0x3320646e, 0x79622d32, 0x6b206574};
    for (int i = 0; i < 8; i++)
        state[4 + i] = load32(key + 4 * i);
    state[12] = counter;
    for (int i = 0; i < 3; i++)
        state[13 + i] = load32(nonce + 4 * i);

    uint8_t stream[CRYPTO_CHACHA_BLOCK];
    for (size_t at = 0; at < n; at += sizeof stream, state[12]++) {
        block(stream, state);
        for (size_t i = 0; i < sizeof stream && at + i < n; i++)
            out[at + i] = in[at + i] ^ stream[i];
    }
    crypto_wipe(stream, sizeof stream);
    crypto_wipe(state, sizeof state);
}

struct poly {
    uint32_t r[5], h[5], pad[4];
};

#define LIMB UINT32_C(0x3ffffff)

static void poly_init(struct poly *p, const uint8_t key[CRYPTO_KEY])
{
    // r, clamped.
    p->r[0] = load32(key) & 0x3ffffff;
    p->r[1] = load32(key + 3) >> 2 & 0x3ffff03;
    p->r[2] = load32(key + 6) >> 4 & 0x3ffc0ff;
    p->r[3] = load32(key + 9) >> 6 & 0x3f03fff;
    p->r[4] = load32(key + 12) >> 8 & 0x00fffff;
    for (int i = 0; i < 5; i++)
        p->h[i] = 0;
    for (int i = 0; i < 4; i++)
        p->pad[i] = load32(key + 16 + 4 * i);
}

// h = (h + m + top * 2^128) * r, mod 2^130 - 5, partly reduced.
static void poly_block(struct poly *p, const uint8_t m[16], uint32_t top)
{
    uint32_t h[5];
    h[0] = p->h[0] + (load32(m) & LIMB);
    h[1] = p->h[1] + (load32(m + 3) >> 2 & LIMB);
    h[2] = p->h[2] + (load32(m + 6) >> 4 & LIMB);
    h[3] = p->h[3] + (load32(m + 9) >> 6 & LIMB);
    h[4] = p->h[4] + (load32(m + 12) >> 8 | top << 24);

    uint64_t d[5];
    for (int i = 0; i < 5; i++) {
        d[i] = 0;
        for (int j = 0; j < 5; j++) {
            // A limb that passes 2^130 comes back times 5.
            uint32_t r = j <= i ? p->r[i - j] : 5 * p->r[5 + i - j];
            d[i] += (uint64_t)h[j] * r;
        }
    }
    uint64_t c = 0;
    for (int i = 0; i < 5; i++) {
        d[i] += c;
        c = d[i] >> 26;
        p->h[i] = (uint32_t)d[i] & LIMB;
    }
    c = c * 5 + p->h[0];
    p->h[0] = (uint32_t)c & LIMB;
    p->h[1] += (uint32_t)(c >> 26);
    crypto_wipe(h, sizeof h);
    crypto_wipe(d, sizeof d);
}

// Whole blocks, then what is left, padded with zeros. That padding is the
// AEAD's; `last` instead pads a short block as Poly1305 alone does, with a one.
static void poly_update(struct poly *p, const uint8_t *m, size_t n, bool last)
{
    for (; n >= 16; m += 16, n -= 16)
        poly_block(p, m, 1);
    if (!n)
        return;
    uint8_t tail[16] = {};
    memcpy(tail, m, n);
    if (last)
        tail[n] = 1;
    poly_block(p, tail, last ? 0 : 1);
    crypto_wipe(tail, sizeof tail);
}

// Writes the tag and wipes p.
static void poly_final(struct poly *p, uint8_t tag[CRYPTO_TAG])
{
    uint32_t *h = p->h, c;
    // Every limb to 26 bits. poly_block left only h[1] a little over, and what
    // leaves the top comes back times 5, so a second pass ends it.
    for (int pass = 0; pass < 2; pass++) {
        c = h[4] >> 26;
        h[4] &= LIMB;
        h[0] += c * 5;
        for (int i = 0; i < 4; i++) {
            h[i + 1] += h[i] >> 26;
            h[i] &= LIMB;
        }
    }

    // g = h - p = h + 5 - 2^130. Its top limb borrows when h is below p.
    uint32_t g[5];
    c = 5;
    for (int i = 0; i < 4; i++) {
        g[i] = h[i] + c;
        c = g[i] >> 26;
        g[i] &= LIMB;
    }
    g[4] = h[4] + c - (UINT32_C(1) << 26);
    uint32_t take = (g[4] >> 31) - 1; // all ones when h >= p
    __asm__ volatile("" : "+r"(take));
    for (int i = 0; i < 5; i++)
        h[i] = (h[i] & ~take) | (g[i] & take);

    // h mod 2^128, plus s.
    uint64_t f = 0;
    for (int i = 0; i < 4; i++) {
        uint32_t word = h[i] >> 6 * i | h[i + 1] << (26 - 6 * i);
        f += (uint64_t)word + p->pad[i];
        store32(tag + 4 * i, (uint32_t)f);
        f >>= 32;
    }
    crypto_wipe(g, sizeof g);
    crypto_wipe(p, sizeof *p);
}

void crypto_poly1305(uint8_t tag[CRYPTO_TAG], const uint8_t key[CRYPTO_KEY], const void *message,
                     size_t n)
{
    struct poly p;
    poly_init(&p, key);
    poly_update(&p, message, n, true);
    poly_final(&p, tag);
}

static void aead_tag(uint8_t tag[CRYPTO_TAG], const uint8_t key[CRYPTO_KEY],
                     const uint8_t nonce[CRYPTO_NONCE], const void *ad, size_t ad_length,
                     const uint8_t *sealed, size_t n)
{
    // The one-time key is the start of block 0 (RFC 8439 §2.6).
    uint8_t one_time[CRYPTO_KEY] = {};
    crypto_chacha20(one_time, one_time, sizeof one_time, key, 0, nonce);
    struct poly p;
    poly_init(&p, one_time);
    poly_update(&p, ad, ad_length, false);
    poly_update(&p, sealed, n, false);
    uint8_t lengths[16];
    store32(lengths, (uint32_t)ad_length);
    store32(lengths + 4, (uint32_t)((uint64_t)ad_length >> 32));
    store32(lengths + 8, (uint32_t)n);
    store32(lengths + 12, (uint32_t)((uint64_t)n >> 32));
    poly_update(&p, lengths, sizeof lengths, false);
    poly_final(&p, tag);
    crypto_wipe(one_time, sizeof one_time);
}

void crypto_aead_seal(uint8_t *out, const uint8_t key[CRYPTO_KEY],
                      const uint8_t nonce[CRYPTO_NONCE], const void *ad, size_t ad_length,
                      const uint8_t *plain, size_t n)
{
    crypto_chacha20(out, plain, n, key, 1, nonce);
    aead_tag(out + n, key, nonce, ad, ad_length, out, n);
}

bool crypto_aead_open(uint8_t *out, const uint8_t key[CRYPTO_KEY],
                      const uint8_t nonce[CRYPTO_NONCE], const void *ad, size_t ad_length,
                      const uint8_t *sealed, size_t length)
{
    if (length < CRYPTO_TAG)
        return false;
    size_t n = length - CRYPTO_TAG;
    uint8_t tag[CRYPTO_TAG];
    aead_tag(tag, key, nonce, ad, ad_length, sealed, n);
    bool ok = crypto_equal(tag, sealed + n, CRYPTO_TAG);
    crypto_wipe(tag, sizeof tag);
    if (ok)
        crypto_chacha20(out, sealed, n, key, 1, nonce);
    return ok;
}
