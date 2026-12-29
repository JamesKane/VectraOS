// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stddef.h>
#include <stdint.h>

// In a hosted build (tests) the functions get a prefix, so that the host's and
// the sanitizer's own are left alone. Portable modules call the plain names, which
// are the host's there: they are declared here as the host declares them.
#if __STDC_HOSTED__
void *memcpy(void *restrict dst, const void *restrict src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memset(void *dst, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
size_t strnlen(const char *s, size_t max);
#define RT_NAME(name) vx_##name
#else
#define RT_NAME(name) name
#endif

void *RT_NAME(memcpy)(void *restrict dst, const void *restrict src, size_t n);
void *RT_NAME(memmove)(void *dst, const void *src, size_t n);
void *RT_NAME(memset)(void *dst, int c, size_t n);
int RT_NAME(memcmp)(const void *a, const void *b, size_t n);
size_t RT_NAME(strlen)(const char *s);
size_t RT_NAME(strnlen)(const char *s, size_t max);

// Comparing names: the host's own when hosted.
#if __STDC_HOSTED__
int strcmp(const char *a, const char *b);
int strncmp(const char *a, const char *b, size_t n);
#else
static inline int strncmp(const char *a, const char *b, size_t n)
{
    for (; n; a++, b++, n--) {
        if (*a != *b || !*a)
            return (unsigned char)*a - (unsigned char)*b;
    }
    return 0;
}

static inline int strcmp(const char *a, const char *b)
{
    return strncmp(a, b, SIZE_MAX);
}
#endif
