// SPDX-License-Identifier: BSD-2-Clause
// Loaded whole, it exits 66 from its library's initializer; each refusing image
// made from it must end otherwise.
#include <canary/canary.h>
#include <urt/runtime.h>

[[gnu::constructor]] static void canary(void)
{
    vx_domain_exit(66);
}

int vx_main(void)
{
    return canary_value() ? 66 : 0;
}
