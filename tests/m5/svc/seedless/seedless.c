// SPDX-License-Identifier: BSD-2-Clause
// See the module: it waits, and that is all. The harness reads what factotum and
// the launcher said.
#include <urt/runtime.h>

int vx_main(void)
{
    const volatile struct vx_support *s = (const void *)VX_SUPPORT_PAGE;
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) != VX_OK)
        return 1;
    // The clock is the counter's: ns by way of its rate.
    uint64_t ticks;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    ticks = __builtin_ia32_rdtsc();
#endif
    uint64_t now = ticks / s->counter_hz * UINT64_C(1000000000);
    (void)vx_signal_wait(never, 1, now + UINT64_C(15000000000), 0, &bits);
    return 0;
}
