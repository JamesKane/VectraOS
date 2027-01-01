// SPDX-License-Identifier: BSD-2-Clause
// The chip's registers in BAR 2. Its own file: a host test has a model of the
// chip in its place.
#include <drv/drv.h>
#include "rge.h"

static uint32_t reg_read(void *ctx, uint32_t reg, unsigned width)
{
    volatile uint8_t *p = (volatile uint8_t *)ctx + reg;
    return width == 1   ? *p
           : width == 2 ? *(volatile uint16_t *)(volatile void *)p
                        : *(volatile uint32_t *)(volatile void *)p;
}

static void reg_write(void *ctx, uint32_t reg, unsigned width, uint32_t value)
{
    volatile uint8_t *p = (volatile uint8_t *)ctx + reg;
    if (width == 1)
        *p = (uint8_t)value;
    else if (width == 2)
        *(volatile uint16_t *)(volatile void *)p = (uint16_t)value;
    else
        *(volatile uint32_t *)(volatile void *)p = value;
}

// The chip's handshakes take microseconds, which a sleep in the kernel would
// round up: spun for.
static void sleep_us(void *ctx, uint32_t us)
{
    (void)ctx;
    if (us >= 100) {
        drv_sleep_us(us);
        return;
    }
    uint64_t until = drv_now() + us * UINT64_C(1000);
    while (drv_now() < until) {
    }
}

bool rge_map(struct rge_hw *hw, struct drv *d)
{
    volatile void *at = drv_bar(d, RGE_BAR, 0, RGE_REGISTERS);
    *hw = (struct rge_hw){reg_read, reg_write, sleep_us, (void *)(uintptr_t)at};
    return at;
}
