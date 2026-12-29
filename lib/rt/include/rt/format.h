// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stdarg.h>
#include <stddef.h>

typedef void vx_out_fn(void *ctx, const char *text, size_t n);

// %% %c %s %.*s %d %u %x %p, with l, ll, z and a zero-padded width.
void vx_format(vx_out_fn *out, void *ctx, const char *fmt, va_list ap)
    __attribute__((format(printf, 3, 0)));

// Always terminates when size > 0. Returns the length the whole text needs.
size_t vx_snprintf(char *buf, size_t size, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));
size_t vx_vsnprintf(char *buf, size_t size, const char *fmt, va_list ap)
    __attribute__((format(printf, 3, 0)));
