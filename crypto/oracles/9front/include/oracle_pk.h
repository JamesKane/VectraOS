// SPDX-License-Identifier: BSD-3-Clause

// 9front's libsec ecc.c and rsaencrypt.c, over libmp, as a test oracle
// for P-256, ECDSA and RSA (D89, D190). Only the crypto tests link it.

#pragma once
#include <stddef.h>
#include <stdint.h>

/// k * point (a 65-byte uncompressed point, or the base point when nil) into `out`; 0, or -1 at infinity.
int libsec_p256_mul(const uint8_t k[32], const uint8_t point[65], uint8_t out[65]);

/// ecdsasign over P-256 with a fresh random nonce: r and s into `r` and `s`; 0.
int libsec_ecdsa_p256_sign(const uint8_t priv[32], const uint8_t *digest, size_t n, uint8_t r[32], uint8_t s[32]);

/// ecdsaverify over P-256: 1 if (r, s) signs `digest` under `pub` (65 bytes), else 0.
int libsec_ecdsa_p256_verify(const uint8_t pub[65], const uint8_t *digest, size_t n, const uint8_t r[32],
                             const uint8_t s[32]);

/// rsaencrypt, the raw public operation in^e mod n, as `nLength` big-endian bytes into `out`; 0.
int libsec_rsa_public(const uint8_t *n, size_t nLength, const uint8_t *e, size_t eLength, const uint8_t *in,
                      size_t inLength, uint8_t *out);
