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
    // A debug build's test: completions are not looked at, and deadlines are
    // short, so that the reset is seen to work. May be null.
    void (*stall)(void);
    // And: the next request's DMA goes where the device may not. May be null.
    void (*stray)(void);
    // Stops the device's DMA and interrupts. True: it is stopped.
    bool (*quiesce)(void);
    // When what is at the device is overdue, on the counter clock; 0: nothing
    // is. And what to do then: reset the device, and fail what it had.
    uint64_t (*deadline)(void);
    void (*expired)(void);
    struct port_server *port; // the framework starts it
    const struct port_host_ops *host;
};

// Says what a unit refused this driver's device: the log's evidence of a fault.
void drv_say_faults(const char *name, const struct vx_stream_fault *fault, uint64_t count);
// Everything up to the loop, which a host test steps itself: probes, serves and
// says ready. A device that cannot be driven ends the program.
struct dispatcher *drv_begin(const struct driver *driver);
// Runs the driver for this instance. It does not return: a device that cannot
// be driven ends with DRV_EXIT_CANNOT.
[[noreturn]] void drv_run(const struct driver *driver);
