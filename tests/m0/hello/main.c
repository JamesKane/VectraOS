// SPDX-License-Identifier: BSD-2-Clause
// A dynamic program. Built and inspected in M0; first run in M3.
#include <sample/sample.h>

[[noreturn]] void _start(void);

void _start(void)
{
    volatile int sum = sample_add(1, 2);
    (void)sum;
    for (;;) {
    }
}
