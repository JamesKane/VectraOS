// SPDX-License-Identifier: BSD-2-Clause
// Its code says so when it runs: the initializer ends the program with 66.
#include <canary/canary.h>
#include <urt/runtime.h>

int canary_value(void)
{
    return 1;
}

[[gnu::constructor]] static void canary(void)
{
    vx_domain_exit(66);
}
