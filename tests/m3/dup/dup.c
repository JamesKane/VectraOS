// SPDX-License-Identifier: BSD-2-Clause
// Exports a name libbase exports: the two cannot be loaded together. The
// initializer is a canary.
#include <urt/runtime.h>

VX_EXPORT void base_mark(char c);

void base_mark(char c)
{
    (void)c;
}

[[gnu::constructor]] static void canary(void)
{
    vx_domain_exit(66);
}
