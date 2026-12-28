// SPDX-License-Identifier: BSD-2-Clause
// The kernel's generator (M01-4 §4.9): ChaCha20 under a leaf lock, rekeyed
// after every draw. Reads need a real source to have seeded it.
#pragma once
#include <stddef.h>
#include <stdint.h>

// Mixes in bytes. A seed from a real source makes the generator ready.
void random_add(const void *bytes, size_t n, bool real);
bool random_ready(void);
void random_read(void *out, size_t n);
// One ChaCha20 block (RFC 8439).
void chacha20_block(const uint32_t key[8], uint32_t counter, const uint32_t nonce[3],
                    uint8_t out[64]);
