// SPDX-License-Identifier: BSD-2-Clause
// HMAC (RFC 2104) and HKDF (RFC 5869) with SHA-256.
#include <crypto/crypto.h>
#include <rt/string.h>

#define BLOCK 64

void crypto_hmac_init(struct crypto_hmac *h, const void *key, size_t key_length)
{
    uint8_t k[BLOCK] = {}, pad[BLOCK];
    if (key_length > BLOCK) {
        sha256_init(&h->inner);
        sha256_update(&h->inner, key, key_length);
        sha256_final(&h->inner, k);
    } else if (key_length) {
        memcpy(k, key, key_length);
    }
    for (int i = 0; i < BLOCK; i++)
        pad[i] = k[i] ^ 0x36;
    sha256_init(&h->inner);
    sha256_update(&h->inner, pad, BLOCK);
    for (int i = 0; i < BLOCK; i++)
        pad[i] = k[i] ^ 0x5c;
    sha256_init(&h->outer);
    sha256_update(&h->outer, pad, BLOCK);
    crypto_wipe(k, sizeof k);
    crypto_wipe(pad, sizeof pad);
}

void crypto_hmac_update(struct crypto_hmac *h, const void *data, size_t n)
{
    sha256_update(&h->inner, data, n);
}

void crypto_hmac_final(struct crypto_hmac *h, uint8_t out[CRYPTO_KEY])
{
    uint8_t digest[CRYPTO_KEY];
    sha256_final(&h->inner, digest);
    sha256_update(&h->outer, digest, sizeof digest);
    sha256_final(&h->outer, out);
    crypto_wipe(digest, sizeof digest);
    crypto_wipe(h, sizeof *h);
}

void crypto_hkdf_extract(uint8_t prk[CRYPTO_KEY], const void *salt, size_t salt_length,
                         const void *ikm, size_t ikm_length)
{
    // An absent salt is 32 zeros, which as an HMAC key is the same as none.
    struct crypto_hmac h;
    crypto_hmac_init(&h, salt, salt_length);
    crypto_hmac_update(&h, ikm, ikm_length);
    crypto_hmac_final(&h, prk);
}

bool crypto_hkdf_expand(uint8_t *out, size_t length, const uint8_t prk[CRYPTO_KEY],
                        const void *info, size_t info_length)
{
    if (length > 255 * CRYPTO_KEY)
        return false;
    uint8_t t[CRYPTO_KEY];
    uint8_t number = 0;
    for (size_t at = 0; at < length;) {
        struct crypto_hmac h;
        crypto_hmac_init(&h, prk, CRYPTO_KEY);
        if (number)
            crypto_hmac_update(&h, t, sizeof t);
        crypto_hmac_update(&h, info, info_length);
        number++;
        crypto_hmac_update(&h, &number, 1);
        crypto_hmac_final(&h, t);
        for (size_t i = 0; i < sizeof t && at < length; i++)
            out[at++] = t[i];
    }
    crypto_wipe(t, sizeof t);
    return true;
}
