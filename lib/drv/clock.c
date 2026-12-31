// SPDX-License-Identifier: BSD-2-Clause
// Its own file: a host test has its own clock.
#include <drv/drv.h>

#define SECOND UINT64_C(1000000000)

uint64_t drv_now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * SECOND + ticks % hz * SECOND / hz;
}

void drv_sleep_us(uint32_t us)
{
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        (void)vx_signal_wait(never, 1, drv_now() + us * UINT64_C(1000), 0, &bits);
    vx_close(&never);
}
