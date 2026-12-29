// SPDX-License-Identifier: BSD-2-Clause
#include <base/base.h>
#include <stddef.h>

const uint32_t base_table[BASE_TABLE] = {[0 ... BASE_TABLE - 1] = 0x5eed5eed};
_Thread_local int base_local = 42;
static _Thread_local int count;

static char trace[64];
static size_t length;

void base_mark(char c)
{
    if (length + 1 < sizeof trace)
        trace[length++] = c;
}

const char *base_trace(void)
{
    return trace;
}

int base_count(void)
{
    return ++count;
}

[[gnu::constructor]] static void up(void)
{
    // A thread-local works in an initializer.
    base_mark(base_local == 42 && base_count() == 1 ? 'b' : '?');
}
