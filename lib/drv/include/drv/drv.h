// SPDX-License-Identifier: BSD-2-Clause
// A driver's grant (drivers §3.3): one VX_START_DEVICE handle for each entry,
// named "KIND NAME INDEX LENGTH":
//
//   mmio config 0 4096     the function's config space, read-only
//   mmio barN PAGE BYTES   part of BAR N, from its page PAGE
//   irq vec 0 COUNT        a line of COUNT message vectors
//   stream dma 0 0         the device's DMA stream
//   port class 0 0         the endpoint the driver serves its class's sessions on
//   ready signal 0 0       the driver's word to devmgr: DRV_READY, DRV_PONG, DRV_STOPPED
//   ping signal 0 0        devmgr's to the driver: DRV_PING, DRV_QUIESCE, and a test's two
#pragma once
#include <urt/runtime.h>

// Nanoseconds of the counter clock.
uint64_t drv_now(void);
void drv_sleep_us(uint32_t us);

// What a driver ends with when this device is not one it can drive: it is not
// started again.
#define DRV_EXIT_CANNOT 3

#define DRV_PIECES 8

// Bits of the ready signal.
#define DRV_READY UINT64_C(1)
#define DRV_PONG UINT64_C(2)    // answers a ping
#define DRV_STOPPED UINT64_C(4) // answers a quiesce: DMA and interrupts are stopped
// Bits of the ping signal.
#define DRV_PING UINT64_C(1)
#define DRV_QUIESCE UINT64_C(2)
#define DRV_HANG UINT64_C(4)    // a debug build falls silent, to be ended for it
#define DRV_STALL UINT64_C(8)   // a debug build loses completions, to be reset for it
#define DRV_STRAY UINT64_C(16)  // a debug build aims its next DMA where it may not
#define DRV_REFUSE UINT64_C(32) // a debug build answers no quiesce from here on

struct drv_piece {
    uint8_t bar;
    uint32_t page;
    uint64_t length;
    volatile uint8_t *at;
    struct handle window;
};

struct drv {
    volatile uint8_t *config;
    struct handle config_window;
    struct drv_piece piece[DRV_PIECES];
    unsigned pieces;
    struct handle line, stream, port, ready, ping;
    unsigned vectors;
    bool confined; // a unit is in front: the device reaches only what is attached
    // Set by a probe that fails, where a new instance may fare better: the
    // driver is then started again, not given up.
    bool retry;
};

// False: the grant is not whole.
bool drv_start(struct drv *d);
// The registers at offset of BAR bar, or null if they were not granted.
volatile void *drv_bar(const struct drv *d, unsigned bar, uint64_t offset, uint64_t length);

// Tries what the grant does not give (drivers I1): registers past a window or
// writes to config space, another line vector, and making a window, line or
// requester from each handle it holds. True: each was refused, and no handle it
// was given is a lease.
bool drv_confined(const struct drv *d);

// A page the device may read and write. address: as the device sees it.
struct drv_page {
    struct handle memory;
    uint8_t *at;
    uint64_t address;
};
// access: what the device may do with it, VX_MAP_READ and VX_MAP_WRITE.
enum vx_status drv_page(struct drv *d, uint32_t access, struct drv_page *out);
