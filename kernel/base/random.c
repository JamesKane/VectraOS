// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/lock.h>
#include <kbase/random.h>
#include <rt/string.h>

static struct lock lock = LOCK_INIT(RANK_LEAF);
static uint32_t key[8];
static bool ready;

static uint32_t rotate(uint32_t v, int n)
{
    return v << n | v >> (32 - n);
}

static void quarter(uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d)
{
    *a += *b, *d = rotate(*d ^ *a, 16);
    *c += *d, *b = rotate(*b ^ *c, 12);
    *a += *b, *d = rotate(*d ^ *a, 8);
    *c += *d, *b = rotate(*b ^ *c, 7);
}

void chacha20_block(const uint32_t k[8], uint32_t counter, const uint32_t nonce[3], uint8_t out[64])
{
    uint32_t s[16] = {0x61707865, 0x3320646e, 0x79622d32, 0x6b206574, k[0], k[1],
                      k[2],       k[3],       k[4],       k[5],       k[6], k[7],
                      counter,    nonce[0],   nonce[1],   nonce[2]},
             w[16];
    memcpy(w, s, sizeof s);
    for (int i = 0; i < 10; i++) {
        quarter(&w[0], &w[4], &w[8], &w[12]);
        quarter(&w[1], &w[5], &w[9], &w[13]);
        quarter(&w[2], &w[6], &w[10], &w[14]);
        quarter(&w[3], &w[7], &w[11], &w[15]);
        quarter(&w[0], &w[5], &w[10], &w[15]);
        quarter(&w[1], &w[6], &w[11], &w[12]);
        quarter(&w[2], &w[7], &w[8], &w[13]);
        quarter(&w[3], &w[4], &w[9], &w[14]);
    }
    for (int i = 0; i < 16; i++) {
        uint32_t v = w[i] + s[i];
        for (int b = 0; b < 4; b++)
            out[4 * i + b] = (uint8_t)(v >> (8 * b));
    }
}

// Under the lock: replaces the key with the generator's next output.
static void rekey(void)
{
    static const uint32_t nonce[3] = {1, 0, 0};
    uint8_t block[64];
    chacha20_block(key, 0, nonce, block);
    memcpy(key, block, sizeof key);
    memset(block, 0, sizeof block);
}

void random_add(const void *bytes, size_t n, bool real)
{
    const uint8_t *p = bytes;
    LOCKED(&lock);
    // Folded in a key's worth at a time, the key rekeyed between: nothing that
    // is added can take away what was there.
    while (n) {
        size_t chunk = n < sizeof key ? n : sizeof key;
        for (size_t i = 0; i < chunk; i++)
            ((uint8_t *)key)[i] ^= p[i];
        rekey();
        p += chunk;
        n -= chunk;
    }
    if (real)
        ready = true;
}

bool random_ready(void)
{
    LOCKED(&lock);
    return ready;
}

void random_read(void *out, size_t n)
{
    static const uint32_t nonce[3] = {0};
    uint8_t *p = out;
    LOCKED(&lock);
    for (uint32_t counter = 0; n; counter++) {
        uint8_t block[64];
        chacha20_block(key, counter, nonce, block);
        size_t chunk = n < 64 ? n : 64;
        memcpy(p, block, chunk);
        p += chunk;
        n -= chunk;
    }
    rekey();
}
