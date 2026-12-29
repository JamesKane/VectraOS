// SPDX-License-Identifier: BSD-2-Clause
#include <stdint.h>
#include <rt/format.h>

static void put_number(vx_out_fn *out, void *ctx, uint64_t value, unsigned base, bool negative,
                       unsigned width, bool zero)
{
    char digits[24];
    unsigned n = 0;
    do {
        digits[n++] = "0123456789abcdef"[value % base];
        value /= base;
    } while (value);

    unsigned len = n + negative;
    if (negative && zero)
        out(ctx, "-", 1);
    for (; len < width; len++)
        out(ctx, zero ? "0" : " ", 1);
    if (negative && !zero)
        out(ctx, "-", 1);
    while (n)
        out(ctx, &digits[--n], 1);
}

void vx_format(vx_out_fn *out, void *ctx, const char *fmt, va_list ap)
{
    while (*fmt) {
        const char *run = fmt;
        while (*fmt && *fmt != '%')
            fmt++;
        if (fmt != run)
            out(ctx, run, (size_t)(fmt - run));
        if (!*fmt)
            break;
        fmt++;

        bool zero = false;
        unsigned width = 0;
        int precision = -1;
        int longs = 0;
        bool size = false;
        if (*fmt == '0') {
            zero = true;
            fmt++;
        }
        while (*fmt >= '0' && *fmt <= '9')
            width = width * 10 + (unsigned)(*fmt++ - '0');
        if (fmt[0] == '.' && fmt[1] == '*') {
            precision = va_arg(ap, int);
            fmt += 2;
        }
        while (*fmt == 'l') {
            longs++;
            fmt++;
        }
        if (*fmt == 'z') {
            size = true;
            fmt++;
        }

        switch (*fmt) {
        case '%':
            out(ctx, "%", 1);
            break;
        case 'c': {
            char c = (char)va_arg(ap, int);
            out(ctx, &c, 1);
            break;
        }
        case 's': {
            const char *s = va_arg(ap, const char *);
            if (!s)
                s = "(null)";
            size_t n = 0;
            while ((precision < 0 || n < (size_t)precision) && s[n])
                n++;
            out(ctx, s, n);
            break;
        }
        case 'd': {
            int64_t v = size        ? (int64_t)va_arg(ap, ptrdiff_t)
                        : longs > 1 ? va_arg(ap, long long)
                        : longs     ? va_arg(ap, long) // vx-allow: long
                                    : va_arg(ap, int);
            uint64_t magnitude = v < 0 ? 0 - (uint64_t)v : (uint64_t)v;
            put_number(out, ctx, magnitude, 10, v < 0, width, zero);
            break;
        }
        case 'u':
        case 'x': {
            uint64_t v = size        ? va_arg(ap, size_t)
                         : longs > 1 ? va_arg(ap, unsigned long long)
                         : longs     ? va_arg(ap, unsigned long) // vx-allow: long
                                     : va_arg(ap, unsigned);
            put_number(out, ctx, v, *fmt == 'x' ? 16 : 10, false, width, zero);
            break;
        }
        case 'p':
            out(ctx, "0x", 2);
            put_number(out, ctx, (uintptr_t)va_arg(ap, void *), 16, false, 16, true);
            break;
        default:
            out(ctx, "%?", 2);
            if (!*fmt)
                return;
            break;
        }
        fmt++;
    }
}

struct buffer {
    char *data;
    size_t size;
    size_t length;
};

static void buffer_out(void *ctx, const char *text, size_t n)
{
    struct buffer *b = ctx;
    for (size_t i = 0; i < n; i++, b->length++) {
        if (b->length + 1 < b->size)
            b->data[b->length] = text[i];
    }
}

size_t vx_vsnprintf(char *buf, size_t size, const char *fmt, va_list ap)
{
    struct buffer b = {buf, size, 0};
    vx_format(buffer_out, &b, fmt, ap);
    if (size)
        buf[b.length < size ? b.length : size - 1] = '\0';
    return b.length;
}

size_t vx_snprintf(char *buf, size_t size, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    size_t length = vx_vsnprintf(buf, size, fmt, ap);
    va_end(ap);
    return length;
}
