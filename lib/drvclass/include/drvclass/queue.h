// SPDX-License-Identifier: BSD-2-Clause
// The requests a driver has at its device (drivers §3.7, §3.10). Each takes a
// slot, with a deadline; those the device has no room for wait, oldest first.
// An overdue request or a fault resets the device: stopped first, and only then
// is what it had failed, so that no buffer is handed back while the device may
// still write it (I3). The third reset in a minute gives the device up.
#pragma once
#include <port/kit.h>

#define DRVQ_SLOTS (PORT_CLIENTS * PORT_DEPTH)

struct drvq_ops {
    // Gives io to the device under slot n. False: no room now.
    bool (*submit)(void *ctx, unsigned n, struct port_io *io);
    // Ends a request: port_complete, but for a model.
    void (*complete)(void *ctx, struct port_io *io, int32_t status, uint32_t count);
    // Resets the device: it holds no address afterwards. False: it will not.
    bool (*stop)(void *ctx);
    // Brings a stopped device up again. False: it does not come back.
    bool (*start)(void *ctx);
    uint64_t (*now)(void *ctx); // in ns
    void *ctx;
};

struct drvq {
    const struct drvq_ops *ops;
    // What a request is allowed: this, and so much for each MiB at the device.
    uint64_t allow_ns, per_mib_ns;
    // How many of the slots are used; at most DRVQ_SLOTS.
    unsigned depth;
    struct {
        struct port_io *io; // null: free
        uint64_t deadline;
    } slot[DRVQ_SLOTS];
    struct port_io *waiting[DRVQ_SLOTS];
    unsigned first, waits;
    unsigned resets;
    uint64_t reset_since;
};

void drvq_init(struct drvq *q, const struct drvq_ops *ops, unsigned depth, uint64_t allow_ns,
               uint64_t per_mib_ns);
// A new request: to the device now, or when there is room.
void drvq_give(struct drvq *q, struct port_io *io);
// The device has room again.
void drvq_feed(struct drvq *q);
// The request the device has finished with in slot n, now the caller's to
// complete; null if the slot is free or n is none.
struct port_io *drvq_take(struct drvq *q, unsigned n);
// What waits of a client that has gone never reaches the device.
void drvq_cancel(struct drvq *q, unsigned client);
// When the first request is overdue, or 0 with none at the device.
uint64_t drvq_deadline(const struct drvq *q);
// The device has failed, or is overdue: reset, what it had ends with why, and
// it goes on. False: it is given up, and the driver ends, touching no buffer.
[[nodiscard]] bool drvq_reset(struct drvq *q, int32_t why);
// drvq_reset with PORT_ERROR_TIMED_OUT if a request is overdue. *reset says one was.
[[nodiscard]] bool drvq_expire(struct drvq *q, bool *reset);
