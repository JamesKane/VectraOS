// SPDX-License-Identifier: BSD-2-Clause
// X25519 (RFC 7748), ChaCha20-Poly1305 (RFC 8439), and HMAC (RFC 2104) and HKDF
// (RFC 5869) over SHA-256. Portable C: no branch and no index depends on a key, a
// plaintext or a shared secret. Lengths are not secret.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <sha256/sha256.h>

#define CRYPTO_KEY 32   // every key, shared secret and SHA-256 hash here
#define CRYPTO_NONCE 12 // of ChaCha20
#define CRYPTO_TAG 16   // of Poly1305
#define CRYPTO_CHACHA_BLOCK 64

// Zeroes memory in a way the compiler may not remove.
void crypto_wipe(void *p, size_t n);
// Whether two byte strings are equal, in a time that depends only on n.
bool crypto_equal(const void *a, const void *b, size_t n);

// The private key is any 32 random bytes: both functions clamp it.
void crypto_x25519_public(uint8_t public_key[CRYPTO_KEY], const uint8_t private_key[CRYPTO_KEY]);
// False when the shared secret is all zero (a low-order point): the caller must
// give up. `shared` is then all zero.
[[nodiscard]] bool crypto_x25519(uint8_t shared[CRYPTO_KEY],
                                 const uint8_t private_key[CRYPTO_KEY],
                                 const uint8_t public_key[CRYPTO_KEY]);

// The key stream from block `counter` on, added to n bytes. out may be in.
// The counter is 32 bits: n is at most (2^32 - counter) blocks.
void crypto_chacha20(uint8_t *out, const uint8_t *in, size_t n, const uint8_t key[CRYPTO_KEY],
                     uint32_t counter, const uint8_t nonce[CRYPTO_NONCE]);
// One message's tag. The key must never be used for a second message.
void crypto_poly1305(uint8_t tag[CRYPTO_TAG], const uint8_t key[CRYPTO_KEY], const void *message,
                     size_t n);

// AEAD_CHACHA20_POLY1305. Writes n + CRYPTO_TAG bytes: the ciphertext, then the
// tag. out may be plain. A (key, nonce) pair must be used once. n is below
// 2^38 - 64 bytes.
void crypto_aead_seal(uint8_t *out, const uint8_t key[CRYPTO_KEY],
                      const uint8_t nonce[CRYPTO_NONCE], const void *ad, size_t ad_length,
                      const uint8_t *plain, size_t n);
// `sealed` is length bytes, the last CRYPTO_TAG of them the tag; out gets
// length - CRYPTO_TAG bytes and may be sealed. False, and out untouched, when
// the message does not open.
[[nodiscard]] bool crypto_aead_open(uint8_t *out, const uint8_t key[CRYPTO_KEY],
                                    const uint8_t nonce[CRYPTO_NONCE], const void *ad,
                                    size_t ad_length, const uint8_t *sealed, size_t length);

struct crypto_hmac {
    struct sha256 inner, outer;
};

void crypto_hmac_init(struct crypto_hmac *h, const void *key, size_t key_length);
void crypto_hmac_update(struct crypto_hmac *h, const void *data, size_t n);
// Also wipes h.
void crypto_hmac_final(struct crypto_hmac *h, uint8_t out[CRYPTO_KEY]);

// salt_length 0 is RFC 5869's absent salt.
void crypto_hkdf_extract(uint8_t prk[CRYPTO_KEY], const void *salt, size_t salt_length,
                         const void *ikm, size_t ikm_length);
// False when length is over 255 * 32. out must not be prk or info.
[[nodiscard]] bool crypto_hkdf_expand(uint8_t *out, size_t length, const uint8_t prk[CRYPTO_KEY],
                                      const void *info, size_t info_length);
