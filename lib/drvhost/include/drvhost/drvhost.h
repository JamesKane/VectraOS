// SPDX-License-Identifier: BSD-2-Clause
// What every driver is, by the framework and not by opting in (drivers §3.7).
#pragma once
#include <dispatch/dispatch.h>
#include <drv/drv.h>
#include <nodeserve/nodeserve.h>
#include <port/kit.h>

struct driver {
    const char *name;
    // Quiets the device, which may be running from firmware or from an instance
    // before, and brings it up. Null, or why this device cannot be driven.
    const char *(*probe)(struct drv *d);
    // One line of the tree's status.
    void (*status)(void *ctx, struct nodetree_text *out);
    // The device's line was raised. Ack before reading what it says.
    void (*interrupted)(void);
    // Stops the device's DMA and interrupts. True: it is stopped.
    bool (*quiesce)(void);
    struct port_server *port; // the framework starts it
    const struct port_host_ops *host;
};

// Runs the driver for this instance. It does not return: a device that cannot
// be driven ends with DRV_EXIT_CANNOT.
[[noreturn]] void drv_run(const struct driver *driver);
