// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stddef.h>
#include <stdint.h>

// In a hosted build (tests) the functions get a prefix, so that the host's and
// the sanitizer's own are left alone.
#if __STDC_HOSTED__
#define RT_NAME(name) vx_##name
#else
#define RT_NAME(name) name
#endif

void *RT_NAME(memcpy)(void *restrict dst, const void *restrict src, size_t n);
void *RT_NAME(memmove)(void *dst, const void *src, size_t n);
void *RT_NAME(memset)(void *dst, int c, size_t n);
int RT_NAME(memcmp)(const void *a, const void *b, size_t n);
size_t RT_NAME(strlen)(const char *s);
