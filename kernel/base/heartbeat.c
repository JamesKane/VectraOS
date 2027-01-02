// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/heartbeat.h>
#include <stdatomic.h>

static _Atomic uint64_t last; // the newest beat, plus 1; 0: none yet
static _Atomic bool confirmed;
static bool warm_boot; // never committed
static bool muted;
static bool gated, refused;
static uint64_t started;

void heartbeat_init(bool unconfirmed, uint64_t now)
{
    gated = unconfirmed;
    refused = false;
    started = now;
    atomic_store(&last, 0);
    atomic_store(&confirmed, false);
    warm_boot = false;
    muted = false;
}

void heartbeat_mute(void)
{
    muted = true;
}

void heartbeat_warm_boot(void)
{
    warm_boot = true;
}

void heartbeat_beat(uint64_t now)
{
    if (!muted)
        atomic_store(&last, now + 1);
}

void heartbeat_confirm(void)
{
    if (!warm_boot)
        atomic_store(&confirmed, true);
}

bool boot_confirmed(void)
{
    return atomic_load(&confirmed);
}

enum heartbeat_gate heartbeat_gate(uint64_t now)
{
    if (!gated || atomic_load(&confirmed))
        return HEARTBEAT_OPEN;
    uint64_t beat = atomic_load(&last);
    // A beat another core sent after `now` was read is fresh.
    if (beat && (beat > now || now - (beat - 1) <= HEARTBEAT_FRESH_NS)) {
        bool back = refused;
        refused = false;
        return back ? HEARTBEAT_RESTORED : HEARTBEAT_OPEN;
    }
    if (!beat && now - started < HEARTBEAT_GRACE_NS)
        return HEARTBEAT_OPEN;
    if (refused)
        return HEARTBEAT_CLOSED;
    refused = true;
    return HEARTBEAT_REFUSED;
}
