// SPDX-License-Identifier: BSD-2-Clause
// One device's instances (drivers §4.3): the order in which an instance is made
// and ended. The effects are the caller's, so the order is tested without a
// kernel. When to start and end one is the supervision library's (<super/super.h>).
#pragma once
#include <abi/abi.h>
#include <pci/pci.h>

struct devrec_effects {
    // Each in turn makes one part of an instance; a failure ends what is made.
    enum vx_status (*lease)(void *ctx); // the instance's, of exactly its grant
    enum vx_status (*windows)(void *ctx);
    // The device's stream, unless one is held still. confined: a unit is in front.
    enum vx_status (*stream)(void *ctx, bool *confined);
    enum vx_status (*vectors)(void *ctx); // the line, and the table written
    enum vx_status (*launch)(void *ctx);  // bus mastering on, and the driver

    // Ends the instance's lease and waits: no window or line of it is left.
    void (*sever)(void *ctx);
    // Drivers §4.3 step 2, on the function itself.
    enum pci_stopped (*stop)(void *ctx);
    void (*stream_end)(void *ctx); // its pages may be used again
    void *ctx;
};

struct devrec_instance {
    const struct devrec_effects *effects;
    bool made;     // something of an instance is there to end
    bool stream;   // a stream is held
    bool confined; // of that stream
    // The device may still use what is attached: the stream and its pages are
    // kept, and no instance is made until a reset is confirmed (I3).
    bool frozen;
    // Removed (§4.4): nothing is done to the device again, and cannot_master
    // once its bus says it can do nothing itself.
    bool gone, cannot_master;
    // Its driver answered an ordered shutdown's quiesce: the device is reset and
    // holds no address, once it is also off its bus and drained (drivers §4.5).
    bool quiesced;
    // The function is to be stopped before its first instance: it may still run
    // commands of a system that died (M07-1 §4.4). Cleared when done.
    bool stop_first;
};

// VX_REVOKED: the device is gone. VX_BUSY: frozen, and another attempt at stopping the device did
// not thaw it.
enum vx_status devrec_start(struct devrec_instance *i);
// After the driver's domain has ended, or never ran. Idempotent.
void devrec_end(struct devrec_instance *i);
// The device is gone (§4.4). Its driver is then ended as any other and
// devrec_end touches no register; a stream with no unit in front stays held
// until the bus says, here, that the device cannot master.
void devrec_remove(struct devrec_instance *i, bool cannot_master);
