// SPDX-License-Identifier: BSD-2-Clause
#include <crypto/crypto.h>

void crypto_wipe(void *p, size_t n)
{
    volatile uint8_t *v = p;
    for (size_t i = 0; i < n; i++)
        v[i] = 0;
    // The memory is taken to be read here.
    __asm__ volatile("" : : "r"(p) : "memory");
}

bool crypto_equal(const void *a, const void *b, size_t n)
{
    const uint8_t *x = a, *y = b;
    uint32_t differ = 0;
    for (size_t i = 0; i < n; i++)
        differ |= (uint32_t)(x[i] ^ y[i]);
    // No early way out for the compiler to find.
    __asm__ volatile("" : "+r"(differ));
    return (differ - 1) >> 31; // 1 only for 0: differ is below 256
}
