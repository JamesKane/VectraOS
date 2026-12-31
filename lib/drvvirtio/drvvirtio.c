// SPDX-License-Identifier: BSD-2-Clause
#include <drvvirtio/drvvirtio.h>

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

static uint32_t load(volatile void *p, unsigned width)
{
    return width == 1   ? *(volatile uint8_t *)p
           : width == 2 ? *(volatile uint16_t *)p
                        : *(volatile uint32_t *)p;
}

static uint32_t config_read(void *ctx, uint32_t offset, unsigned width)
{
    const struct drv_virtio *v = ctx;
    if (offset > VX_PAGE_SIZE - width || offset % width)
        return 0;
    return load(v->drv->config + offset, width);
}

// The granted register, or null: what the device says of itself is checked
// against what was mapped.
static volatile void *reg(const struct drv_virtio *v, enum virtio_region r, uint32_t offset,
                          unsigned width)
{
    const struct virtio_place *p = &v->layout.region[r];
    uint64_t at = (uint64_t)p->offset + offset;
    if (offset > p->length || width > p->length - offset || at % width)
        return nullptr;
    return drv_bar(v->drv, p->bar, at, width);
}

static uint32_t reg_read(void *ctx, enum virtio_region r, uint32_t offset, unsigned width)
{
    volatile void *p = reg(ctx, r, offset, width);
    return p ? load(p, width) : 0;
}

static void reg_write(void *ctx, enum virtio_region r, uint32_t offset, unsigned width, uint32_t x)
{
    volatile void *p = reg(ctx, r, offset, width);
    if (!p)
        return;
    if (width == 1)
        *(volatile uint8_t *)p = (uint8_t)x;
    else if (width == 2)
        *(volatile uint16_t *)p = (uint16_t)x;
    else
        *(volatile uint32_t *)p = x;
}

static void sleep_us(void *ctx, uint32_t us)
{
    (void)ctx;
    drv_sleep_us(us);
}

bool drv_virtio_start(struct drv_virtio *v, struct drv *d)
{
    *v = (struct drv_virtio){.drv = d};
    if (!virtio_layout(config_read, v, &v->layout))
        return false;
    v->hw = (struct virtio_hw){reg_read, reg_write, sleep_us, v, v->layout.notify_multiplier};
    return true;
}
