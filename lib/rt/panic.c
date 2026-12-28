// SPDX-License-Identifier: BSD-2-Clause
#include <rt/format.h>
#include <rt/panic.h>

static bool panicking;

static void out(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    panic_write(text, n);
}

void panic(const char *fmt, ...)
{
    if (!panicking) {
        panicking = true;
        va_list ap;
        va_start(ap, fmt);
        panic_write("panic: ", 7);
        vx_format(out, nullptr, fmt, ap);
        panic_write("\n", 1);
        va_end(ap);
    }
    panic_halt();
}
