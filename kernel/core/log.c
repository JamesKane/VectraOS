// SPDX-License-Identifier: BSD-2-Clause
#include <kernel/log.h>
#include <kernel/machine.h>
#include <rt/format.h>
#include <stdarg.h>
#include <stdatomic.h>

// One line at a time. A panic writes without it (panic.c).
static atomic_flag console = ATOMIC_FLAG_INIT;

static void lock(void)
{
    while (atomic_flag_test_and_set_explicit(&console, memory_order_acquire))
        machine_spin();
}

static void unlock(void)
{
    atomic_flag_clear_explicit(&console, memory_order_release);
}

static void out(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    machine_console_write(text, n);
}

void klog(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    lock();
    vx_format(out, nullptr, fmt, ap);
    unlock();
    va_end(ap);
}

void klog_line(const char *text, size_t n)
{
    lock();
    machine_console_write(text, n);
    machine_console_write("\n", 1);
    unlock();
}
