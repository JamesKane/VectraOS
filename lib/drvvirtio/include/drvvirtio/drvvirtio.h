// SPDX-License-Identifier: BSD-2-Clause
// A virtio device behind a driver's grant (<drv/drv.h>), and the clock a driver
// waits by.
#pragma once
#include <drv/drv.h>
#include <virtio/virtio.h>

struct drv_virtio {
    struct drv *drv;
    struct virtio_layout layout;
    struct virtio_hw hw;
};

// Finds the registers through config space. False: not a modern virtio device,
// or they were not granted.
bool drv_virtio_start(struct drv_virtio *v, struct drv *d);

// Nanoseconds of the counter clock.
uint64_t drv_now(void);
void drv_sleep_us(uint32_t us);
