// SPDX-License-Identifier: BSD-2-Clause
// Static TLS in a library opened later: there is no place for it, so it is
// refused. The initializer is a canary.
#include <urt/runtime.h>

[[gnu::tls_model("initial-exec")]] static _Thread_local int fixed = 1;

[[gnu::constructor]] static void canary(void)
{
    vx_domain_exit(66);
}

VX_EXPORT int *ietls_address(void);

int *ietls_address(void)
{
    return &fixed;
}
